// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {WOOFiDeployScript} from "../../../script/deploy/woofi/WOOFiDeployScript.sol";
import {DeployWOOFiRobinhoodScript} from "../../../script/deploy/woofi/DeployWOOFiRobinhood.s.sol";
import {IUniversalRouter, IV4Quoter, WOOFiEndToEndTestBase} from "./WOOFiEndToEndTestBase.sol";

/// @notice End-to-end on a Robinhood Chain fork with `DeployWOOFiRobinhood.s.sol`: the deployer keeps gateway
///         ownership. Universal Router V2.1.1, the only version on the chain.
/// @dev `FORK_RPC_URL_4663` and optional `FORK_BLOCK_NUMBER_4663`; skips when the RPC is unset. Needs `cast` (ffi).
contract WOOFiEndToEndRobinhoodForkTest is WOOFiEndToEndTestBase {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    function _chainId() internal pure override returns (uint256) {
        return 4663;
    }

    function _newScript() internal override returns (WOOFiDeployScript) {
        return new DeployWOOFiRobinhoodScript();
    }

    function _universalRouter() internal pure override returns (IUniversalRouter) {
        return IUniversalRouter(0x8876789976dEcBfCbBbe364623C63652db8C0904);
    }

    function _routerIsV2_1() internal pure override returns (bool) {
        return true;
    }

    function _v4Quoter() internal pure override returns (IV4Quoter) {
        return IV4Quoter(0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94);
    }

    /// @dev The Wooracle's `staleDuration` on Robinhood Chain
    function _maxPriceAge() internal pure override returns (uint256) {
        return 60;
    }

    function _referenceTrade() internal pure override returns (address, address, uint256) {
        return (WETH, USDG, 1e18);
    }

    function test_e2e_deployerOwnsGateway() public view {
        assertEq(owner, deployer, "no ownership handoff on Robinhood Chain");
    }

    function test_e2e_wethToUsdg() public {
        _assertEndToEnd(WETH, USDG, 1e18);
    }

    function test_e2e_usdgToWeth() public {
        _assertEndToEnd(USDG, WETH, 3000e6);
    }
}
