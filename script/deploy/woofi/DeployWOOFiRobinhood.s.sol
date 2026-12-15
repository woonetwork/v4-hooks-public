// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {WOOFiDeployScript} from "./WOOFiDeployScript.sol";

/// @notice WOOFi on Robinhood Chain: one pool, WETH/USDG (WooPP's quote token, 6 decimals), the only pair WooPP
///         prices there. The Wooracle's `staleDuration` is 60s, so MAX_PRICE_AGE must not exceed 60. The deployer stays
///         gateway owner; it moves to the WOOFi Safe later, on every chain at once. See `WOOFiDeployScript` for how to
///         mine the hook salt and run it.
contract DeployWOOFiRobinhoodScript is WOOFiDeployScript {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    function poolManager() public pure override returns (IPoolManager) {
        return IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    }

    function tokens() public pure override returns (address[] memory list) {
        list = new address[](2);
        list[0] = USDG;
        list[1] = WETH;
    }

    function nextOwner() public pure override returns (address) {
        return address(0);
    }
}
