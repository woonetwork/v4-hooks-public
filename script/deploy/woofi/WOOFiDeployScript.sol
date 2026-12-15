// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IV4ProtocolFeeRuleset} from "@protocol-fees/interfaces/IV4FeePolicy.sol";
import {WOOFiAggregator} from "../../../src/aggregator-hooks/implementations/WOOFi/WOOFiAggregator.sol";
import {WOOFiGateway} from "../../../src/aggregator-hooks/implementations/WOOFi/WOOFiGateway.sol";
import {IWOOFiGateway} from "../../../src/aggregator-hooks/implementations/WOOFi/interfaces/IWOOFiGateway.sol";
import {IWooPPV2} from "../../../src/aggregator-hooks/implementations/WOOFi/interfaces/IWooPPV2.sol";

/// @notice Deploys WOOFiGateway and WOOFiAggregator, configures the gateway, and initializes one pool per pair of
///         the launch tokens. Each chain's script supplies its PoolManager, its launch tokens and who the gateway
///         ownership goes to.
/// @dev Both contracts go through the deterministic CREATE2 deployer. WooPPV2 has the same address on every chain, so
///      the gateway's address only depends on the deployer (the same deployer gets the same gateway everywhere), and
///      the hook's init code hash is known up front and its salt can be mined offline:
///
///        HASH=$(FOUNDRY_PROFILE=aggregator_hooks forge script script/deploy/woofi/DeployWOOFi<Chain>.s.sol \
///          --sig "hookInitCodeHash(address)" $DEPLOYER)
///        cast create2 --starts-with 77 --ends-with 2888 --deployer 0x4e59b44847b379578588920cA78FbF26c0B4956C \
///          --init-code-hash $HASH
///
///      (`77` is the WOOFi aggregator ID; `2888` the hook's permission bits; the hook's address depends on the
///      PoolManager, so each chain needs its own salt.) Then run with HOOK_SALT, MAX_PRICE_AGE, SPREAD_PER_SECOND,
///      MAX_NOTIONAL_PER_SWAP and optional PAUSERS. Deploy with the `aggregator_hooks` profile: the gateway's address
///      is the hash of its bytecode, so a different build gives a different gateway than on the other chains.
///      Every step is skipped once done, so a broadcast cut short can be finished by running the script again with
///      the same parameters. Afterwards, `check` compares the deployment with the gateway it replaces.
abstract contract WOOFiDeployScript is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    IWooPPV2 constant WOOPP = IWooPPV2(0x5520385bFcf07Ec87C4c53A7d8d65595Dff69FA4);

    bytes32 constant GATEWAY_SALT = keccak256("WOOFiGateway");
    uint8 constant HOOK_ID = 0x77;
    uint160 constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
            | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
    );
    uint160 constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;

    /// @dev Highest per-swap notional cap `deploy` accepts, in whole quote tokens. With the lower bound of one whole
    ///      token (or zero, to deploy closed), it rejects a cap written in the wrong decimals: WooPP's quote token
    ///      has 6 on most chains and 18 on BNB Chain.
    uint256 constant MAX_NOTIONAL_CEILING = 100_000;

    /// @dev What `verify` sells into each pool, in quote token units: 10 whole tokens
    uint256 constant VERIFY_NOTIONAL = 10;

    struct Config {
        bytes32 hookSalt;
        uint256 maxPriceAge;
        uint256 spreadPerSecond;
        uint256 maxNotionalPerSwap;
        address[] pausers;
    }

    /// @notice The chain's Uniswap v4 PoolManager
    function poolManager() public pure virtual returns (IPoolManager);

    /// @notice The launch tokens: every pair among them gets a pool
    function tokens() public pure virtual returns (address[] memory);

    /// @notice Who gateway ownership is offered to at the end (Ownable2Step: they must call `acceptOwnership`), or
    ///         zero to leave the deployer as owner
    function nextOwner() public pure virtual returns (address);

    function run() external returns (WOOFiGateway gateway, WOOFiAggregator hook) {
        (, address deployer,) = vm.readCallers();
        return deploy(_envConfig(vm.envBytes32("HOOK_SALT")), deployer);
    }

    function gatewayAddress(address deployer) public pure returns (address) {
        return _create2Address(GATEWAY_SALT, keccak256(_gatewayInitCode(deployer)));
    }

    /// @notice What to mine the hook salt against
    function hookInitCodeHash(address deployer) public pure returns (bytes32) {
        return keccak256(_hookInitCode(gatewayAddress(deployer)));
    }

    function deploy(Config memory config, address deployer)
        public
        returns (WOOFiGateway gateway, WOOFiAggregator hook)
    {
        uint256 unit = _quoteUnit();
        require(
            config.maxNotionalPerSwap == 0
                || (config.maxNotionalPerSwap >= unit && config.maxNotionalPerSwap <= MAX_NOTIONAL_CEILING * unit),
            "notional cap not in the quote token's decimals"
        );

        vm.startBroadcast(deployer);

        gateway = WOOFiGateway(_create2(GATEWAY_SALT, _gatewayInitCode(deployer)));
        hook = WOOFiAggregator(payable(_create2(config.hookSalt, _hookInitCode(address(gateway)))));
        require(uint160(address(hook)) & Hooks.ALL_HOOK_MASK == HOOK_FLAGS, "hook permission bits");
        require(uint8(uint160(address(hook)) >> 152) == HOOK_ID, "hook ID byte");

        if (gateway.hook() != address(hook)) gateway.setHook(address(hook));
        address[] memory list = tokens();
        for (uint256 i; i < list.length; ++i) {
            if (!gateway.isTokenAllowed(list[i])) gateway.setTokenAllowed(list[i], true);
        }
        if (gateway.maxPriceAge() != config.maxPriceAge || gateway.spreadPerSecond() != config.spreadPerSecond) {
            gateway.setPricing(config.maxPriceAge, config.spreadPerSecond);
        }
        if (gateway.maxNotionalPerSwap() != config.maxNotionalPerSwap) {
            gateway.setMaxNotionalPerSwap(config.maxNotionalPerSwap);
        }
        for (uint256 i; i < config.pausers.length; ++i) {
            if (!gateway.isPauser(config.pausers[i])) gateway.setPauser(config.pausers[i], true);
        }

        IPoolManager manager = poolManager();
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                PoolKey memory key = _poolKey(hook, list[i], list[j]);
                (uint160 sqrtPriceX96,,,) = manager.getSlot0(key.toId());
                if (sqrtPriceX96 == 0) manager.initialize(key, SQRT_PRICE_1_1);
            }
        }

        address next = nextOwner();
        if (next != address(0) && gateway.owner() != next && gateway.pendingOwner() != next) {
            gateway.transferOwnership(next);
        }
        vm.stopBroadcast();

        console2.log("WOOFiGateway:", address(gateway));
        console2.log("WOOFiAggregator:", address(hook));
    }

    /// @notice `verify` for a live deployment, expecting the settings of the gateway it replaces, so that a mistyped
    ///         deploy parameter shows up as a mismatch. Sends nothing:
    ///
    ///           FOUNDRY_PROFILE=aggregator_hooks forge script script/deploy/woofi/DeployWOOFi<Chain>.s.sol \
    ///             --sig "check(address,address,address)" $DEPLOYER $HOOK $PREVIOUS_GATEWAY --rpc-url $RPC_URL
    ///
    ///         On a chain without a previous gateway, pass zero: the settings are then read from the environment
    ///         variables `run` takes (HOOK_SALT aside).
    /// @dev The deployer is the only pauser the previous gateway is expected to have had
    function check(address deployer, WOOFiAggregator hook, WOOFiGateway previous) external {
        if (address(previous) == address(0)) return verify(_envConfig(bytes32(0)), deployer, hook);
        address[] memory pausers = new address[](previous.isPauser(deployer) ? 1 : 0);
        if (pausers.length > 0) pausers[0] = deployer;
        verify(
            Config({
                hookSalt: bytes32(0),
                maxPriceAge: previous.maxPriceAge(),
                spreadPerSecond: previous.spreadPerSecond(),
                maxNotionalPerSwap: previous.maxNotionalPerSwap(),
                pausers: pausers
            }),
            deployer,
            hook
        );
    }

    /// @notice Reverts unless `deploy` has completed for `deployer` with `config` (the salt aside) and the hook quotes
    ///         every pool both ways that WooPP itself can fill, then logs the pool IDs
    /// @dev WooPP can be short of a token for a while (it cannot sell more than its reserve), which no deployment
    ///      fixes, so such a direction is only logged; at least one must quote
    function verify(Config memory config, address deployer, WOOFiAggregator hook) public {
        WOOFiGateway gateway = WOOFiGateway(gatewayAddress(deployer));
        require(address(gateway).code.length > 0, "no gateway at the deployer's address");
        require(address(gateway.wooPP()) == address(WOOPP), "gateway: WooPP");
        require(gateway.hook() == address(hook), "gateway: hook");
        require(address(hook.gateway()) == address(gateway), "hook: gateway");
        require(address(hook.poolManager()) == address(poolManager()), "hook: PoolManager");
        require(uint160(address(hook)) & Hooks.ALL_HOOK_MASK == HOOK_FLAGS, "hook permission bits");
        require(uint8(uint160(address(hook)) >> 152) == HOOK_ID, "hook ID byte");
        require(hook.supportsInterface(type(IV4ProtocolFeeRuleset).interfaceId), "hook: fee ruleset interface");

        address next = nextOwner();
        if (gateway.owner() == deployer) require(gateway.pendingOwner() == next, "gateway: pending owner");
        else require(next != address(0) && gateway.owner() == next, "gateway: owner");

        require(gateway.maxPriceAge() == config.maxPriceAge, "gateway: maxPriceAge");
        require(gateway.spreadPerSecond() == config.spreadPerSecond, "gateway: spreadPerSecond");
        require(gateway.maxNotionalPerSwap() == config.maxNotionalPerSwap, "gateway: maxNotionalPerSwap");
        for (uint256 i; i < config.pausers.length; ++i) {
            require(gateway.isPauser(config.pausers[i]), "gateway: pauser");
        }
        require(hook.isLive(), "hook not live");

        address[] memory list = tokens();
        for (uint256 i; i < list.length; ++i) {
            require(gateway.isTokenAllowed(list[i]), string.concat("token not allowed: ", _symbol(list[i])));
        }
        uint256 quoted;
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                quoted += _verifyPool(hook, list[i], list[j]);
            }
        }
        require(quoted > 0, "no quotes");
    }

    /// @dev The pool is initialized on this hook and quotes `VERIFY_NOTIONAL` worth both ways
    /// @return quoted How many of the two directions quoted
    function _verifyPool(WOOFiAggregator hook, address a, address b) internal returns (uint256 quoted) {
        PoolKey memory key = _poolKey(hook, a, b);
        PoolId id = key.toId();
        string memory name = string.concat(_symbol(a), "/", _symbol(b));
        (uint160 sqrtPriceX96,,,) = poolManager().getSlot0(id);
        require(sqrtPriceX96 != 0, string.concat("pool not initialized: ", name));
        (Currency currency0,,,,) = hook.poolKeys(id);
        require(currency0 == key.currency0, string.concat("pool not registered: ", name));
        if (_verifyQuote(hook, id, a, b)) ++quoted;
        if (_verifyQuote(hook, id, b, a)) ++quoted;
        console2.log(name, vm.toString(PoolId.unwrap(id)));
    }

    /// @return quoted Whether the hook quoted; false when WooPP itself cannot fill
    function _verifyQuote(WOOFiAggregator hook, PoolId id, address tokenIn, address tokenOut)
        internal
        returns (bool quoted)
    {
        address quoteToken = WOOPP.quoteToken();
        uint256 notional = VERIFY_NOTIONAL * _quoteUnit();
        uint256 amountIn = tokenIn == quoteToken ? notional : WOOPP.tryQuery(quoteToken, tokenIn, notional);
        string memory name = string.concat(_symbol(tokenIn), " -> ", _symbol(tokenOut));
        if (amountIn > 0) {
            try hook.quote(tokenIn < tokenOut, -int256(amountIn), id) returns (uint256 amountOut) {
                require(amountOut > 0, string.concat("zero quote: ", name));
                return true;
            } catch {}
            try WOOPP.query(tokenIn, tokenOut, amountIn) {
                revert(string.concat("quote failed although WooPP fills: ", name));
            } catch {}
        }
        console2.log("WARNING: WooPP cannot fill", name);
    }

    function _envConfig(bytes32 hookSalt) internal view returns (Config memory) {
        return Config({
            hookSalt: hookSalt,
            maxPriceAge: vm.envUint("MAX_PRICE_AGE"),
            spreadPerSecond: vm.envUint("SPREAD_PER_SECOND"),
            maxNotionalPerSwap: vm.envUint("MAX_NOTIONAL_PER_SWAP"),
            pausers: vm.envOr("PAUSERS", ",", new address[](0))
        });
    }

    function _quoteUnit() internal view returns (uint256) {
        return 10 ** IERC20Metadata(WOOPP.quoteToken()).decimals();
    }

    function _symbol(address token) internal view returns (string memory) {
        return IERC20Metadata(token).symbol();
    }

    function _poolKey(WOOFiAggregator hook, address a, address b) internal pure returns (PoolKey memory) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return PoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            fee: 0, // WOOFiAggregator.POOL_FEE
            tickSpacing: 1, // WOOFiAggregator.POOL_TICK_SPACING
            hooks: IHooks(address(hook))
        });
    }

    function _gatewayInitCode(address deployer) internal pure returns (bytes memory) {
        return abi.encodePacked(type(WOOFiGateway).creationCode, abi.encode(WOOPP, deployer));
    }

    function _hookInitCode(address gateway) internal pure returns (bytes memory) {
        return abi.encodePacked(type(WOOFiAggregator).creationCode, abi.encode(poolManager(), IWOOFiGateway(gateway)));
    }

    /// @dev Reuses the address when the contract is already there, e.g. when someone deploys the same init code first:
    ///      the result is identical, as the owner and constructor args are part of the address
    function _create2(bytes32 salt, bytes memory initCode) internal returns (address deployed) {
        deployed = _create2Address(salt, keccak256(initCode));
        if (deployed.code.length > 0) return deployed;
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && deployed.code.length > 0, "CREATE2 deployment failed");
    }

    function _create2Address(bytes32 salt, bytes32 initCodeHash) internal pure returns (address) {
        return
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initCodeHash)))));
    }
}
