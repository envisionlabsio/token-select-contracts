// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IUniswapV3Factory} from "../interfaces/IUniswapV3Factory.sol";

/**
 * @title V3MathLib
 * @dev External library combining TickMath (sqrt price ↔ tick conversions) and V3PoolUtils
 *      (pool utilities). Deployed separately and linked at compile time to reduce token bytecode.
 */
library V3MathLib {

    // ============================================================
    //                     TICK MATH CONSTANTS
    // ============================================================

    /// @dev The minimum tick that may be passed to #getSqrtRatioAtTick computed from log base 1.0001 of 2**-128
    int24 internal constant MIN_TICK = -887272;
    /// @dev The maximum tick that may be passed to #getSqrtRatioAtTick computed from log base 1.0001 of 2**128
    int24 internal constant MAX_TICK = 887272;

    /// @dev The minimum value that can be returned from #getSqrtRatioAtTick. Equivalent to getSqrtRatioAtTick(MIN_TICK)
    uint160 internal constant MIN_SQRT_RATIO = 4295128739;
    /// @dev The maximum value that can be returned from #getSqrtRatioAtTick. Equivalent to getSqrtRatioAtTick(MAX_TICK)
    uint160 internal constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    // ============================================================
    //                     TICK MATH FUNCTIONS
    // ============================================================

    /// @notice Calculates sqrt(1.0001^tick) * 2^96
    /// @dev Throws if |tick| > max tick
    /// @param tick The input tick for the calculation
    /// @return sqrtPriceX96 A Fixed point Q64.96 number representing the sqrt of the ratio of the two assets (token1/token0)
    /// at the given tick
    function getSqrtRatioAtTick(int24 tick) external pure returns (uint160 sqrtPriceX96) {
        return _getSqrtRatioAtTick(tick);
    }

    /// @dev Internal implementation used by both external getSqrtRatioAtTick and getTickAtSqrtRatio
    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        require(absTick <= uint256(int256(MAX_TICK)), 'TickMath: TICK_OUT_OF_RANGE');

        uint256 ratio = absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
        if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
        if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;

        if (tick > 0) ratio = type(uint256).max / ratio;

        // this divides by 1<<32 rounding up to go from a Q128.128 to a Q128.96.
        // we then downcast because we know the result always fits within 160 bits due to our tick input constraint
        // we round up in the division so getTickAtSqrtRatio of the output price is always consistent
        sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
    }

    /// @notice Calculates the greatest tick value such that getRatioAtTick(tick) <= ratio
    /// @dev Throws in case sqrtPriceX96 < MIN_SQRT_RATIO, as MIN_SQRT_RATIO is the lowest value getRatioAtTick may
    /// return.
    /// @param sqrtPriceX96 The sqrt ratio for which to compute the tick as a Q64.96
    /// @return tick The greatest tick for which the ratio is less than or equal to the input ratio
    function getTickAtSqrtRatio(uint160 sqrtPriceX96) external pure returns (int24 tick) {
        return _getTickAtSqrtRatio(sqrtPriceX96);
    }

    // ============================================================
    //                    V3 POOL UTILITY FUNCTIONS
    // ============================================================

    /**
     * @dev Get token ordering and amounts for V3 position
     */
    function getTokenOrderAndAmounts(
        address tokenAddress,
        address wethAddress,
        uint256 liquidityTokens,
        uint256 liquidityETH
    ) external pure returns (
        address token0,
        address token1,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) {
        if (tokenAddress < wethAddress) {
            token0 = tokenAddress;
            token1 = wethAddress;
            amount0Desired = liquidityTokens;
            amount1Desired = liquidityETH;
        } else {
            token0 = wethAddress;
            token1 = tokenAddress;
            amount0Desired = liquidityETH;
            amount1Desired = liquidityTokens;
        }
    }

    /**
     * @dev Calculate tick range for full range liquidity position
     */
    function calculateTickRange(
        IUniswapV3Factory factory,
        uint24 poolFee
    ) external view returns (int24 tickLower, int24 tickUpper) {
        int24 tickSpacing = factory.feeAmountTickSpacing(poolFee);
        tickLower = minUsableTick(tickSpacing);
        tickUpper = maxUsableTick(tickSpacing);
    }

    /**
     * @dev Returns the minimum usable tick based on tick spacing
     */
    function minUsableTick(int24 tickSpacing) public pure returns (int24 minTick) {
        // Canonical Uniswap form: the lowest multiple of tickSpacing that is >= MIN_TICK.
        // Integer division truncates toward zero, so this is sign-safe.
        return (MIN_TICK / tickSpacing) * tickSpacing;
    }

    /**
     * @dev Returns the maximum usable tick based on the tick spacing
     */
    function maxUsableTick(int24 tickSpacing) public pure returns (int24 maxTick) {
        return MAX_TICK - (MAX_TICK % tickSpacing);
    }

    /**
     * @dev Determine which amounts correspond to tokens vs ETH based on token ordering
     */
    function parseAmountsUsed(
        address tokenAddress,
        address wethAddress,
        uint256 amount0Used,
        uint256 amount1Used
    ) external pure returns (uint256 actualTokensUsed, uint256 actualETHUsed) {
        if (tokenAddress < wethAddress) {
            actualTokensUsed = amount0Used;
            actualETHUsed = amount1Used;
        } else {
            actualTokensUsed = amount1Used;
            actualETHUsed = amount0Used;
        }
    }

    /**
     * @dev Calculate aligned tick for pool initialization (with rounding)
     */
    function calculateAlignedTick(
        IUniswapV3Factory factory,
        uint24 poolFee,
        uint256 liquidityTokens,
        uint256 liquidityETH,
        address tokenAddress,
        address wethAddress
    ) external view returns (
        int24 alignedTick
        ) {
        int24 initialTick = _calculateInitialTick(
            liquidityTokens,
            liquidityETH,
            tokenAddress,
            wethAddress
        );

        int24 tickSpacing = factory.feeAmountTickSpacing(poolFee);
        alignedTick = (initialTick / tickSpacing) * tickSpacing;

        // Adjust rounding based on token ordering to maximize ETH usage
        if (tokenAddress < wethAddress) {
            // Token is token0, WETH is token1 — Round DOWN
            if (alignedTick > initialTick) {
                alignedTick -= tickSpacing;
            }
        } else {
            // WETH is token0, Token is token1 — Round UP
            if (alignedTick < initialTick) {
                alignedTick += tickSpacing;
            }
        }
    }

    // ============================================================
    //              INTERNAL HELPERS (moved from PresaleMath)
    // ============================================================

    /**
     * @dev Integer square root function using Babylonian method
     */
    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    /**
     * @dev Calculate initial tick to match liquidity ratio for Uniswap V3
     * @param liquidityTokens Exact number of tokens going to liquidity
     * @param liquidityETH Exact amount of ETH going to liquidity
     * @param tokenAddr This token's address
     * @param wethAddr WETH address
     * @return tick The calculated initial tick
     */
    function _calculateInitialTick(
        uint256 liquidityTokens,
        uint256 liquidityETH,
        address tokenAddr,
        address wethAddr
    ) internal pure returns (int24 tick) {
        require(liquidityTokens > 0 && liquidityETH > 0, "PresaleMath: Invalid amounts");

        // Initialize at the EXACT price where our ratio works
        // price = token1_amount / token0_amount (always, regardless of which token is which)

        uint256 price;
        if (tokenAddr < wethAddr) {
            // Token is token0, WETH is token1
            // price = token1/token0 = liquidityETH/liquidityTokens
            price = (liquidityETH * 1e18) / liquidityTokens;
        } else {
            // WETH is token0, Token is token1
            // price = token1/token0 = liquidityTokens/liquidityETH
            price = (liquidityTokens * 1e18) / liquidityETH;
        }

        // Calculate sqrt of the price (properly scaled)
        uint256 sqrtPrice = _sqrt(price);

        // Convert to sqrtPriceX96
        uint160 sqrtPriceX96 = uint160((sqrtPrice * (2**96)) / 1e9); // Note: /1e9 not /1e18

        return _getTickAtSqrtRatio(sqrtPriceX96);
    }

    /**
     * @dev Internal getTickAtSqrtRatio (avoids external self-call)
     */
    function _getTickAtSqrtRatio(uint160 sqrtPriceX96) internal pure returns (int24 tick) {
        require(sqrtPriceX96 >= MIN_SQRT_RATIO && sqrtPriceX96 < MAX_SQRT_RATIO, 'TickMath: SQRT_RATIO_OUT_OF_BOUNDS');
        uint256 ratio = uint256(sqrtPriceX96) << 32;

        uint256 r = ratio;
        uint256 msb = 0;

        assembly { let f := shl(7, gt(r, 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(6, gt(r, 0xFFFFFFFFFFFFFFFF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(5, gt(r, 0xFFFFFFFF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(4, gt(r, 0xFFFF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(3, gt(r, 0xFF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(2, gt(r, 0xF)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := shl(1, gt(r, 0x3)) msb := or(msb, f) r := shr(f, r) }
        assembly { let f := gt(r, 0x1) msb := or(msb, f) }

        if (msb >= 128) r = ratio >> (msb - 127);
        else r = ratio << (127 - msb);

        int256 log_2 = (int256(msb) - 128) << 64;

        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(63, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(62, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(61, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(60, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(59, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(58, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(57, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(56, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(55, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(54, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(53, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(52, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(51, f)) r := shr(f, r) }
        assembly { r := shr(127, mul(r, r)) let f := shr(128, r) log_2 := or(log_2, shl(50, f)) }

        int256 log_sqrt10001 = log_2 * 255738958999603826347141;

        int24 tickLow = int24((log_sqrt10001 - 3402992956809132418596140100660247210) >> 128);
        int24 tickHi = int24((log_sqrt10001 + 291339464771989622907027621153398088495) >> 128);

        tick = tickLow == tickHi ? tickLow : _getSqrtRatioAtTick(tickHi) <= sqrtPriceX96 ? tickHi : tickLow;
    }
}
