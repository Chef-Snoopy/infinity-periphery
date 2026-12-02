// SPDX-License-Identifier: MIT
// Copyright 2023 Universal Navigation Inc.
// Copyright (C) 2026 PancakeSwap
pragma solidity ^0.8.0;

import {IERC165} from "openzeppelin-contracts/contracts/utils/introspection/IERC165.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";

/// @title CL hook statistics interface
/// @notice Interface for hook-managed reserves and immediately available liquidity
interface ICLHookStats is IERC165 {
    /// @notice Returns total reserves managed by the hook for a pool
    function getReserves(PoolKey calldata key) external view returns (uint256 amount0, uint256 amount1);

    /// @notice Returns hook-managed assets immediately available for swapping
    function getEffectiveLiquidity(PoolKey calldata key) external view returns (uint256 amount0, uint256 amount1);

    /// @notice Returns the hook whose statistics this contract reports
    function hook() external view returns (address);
}
