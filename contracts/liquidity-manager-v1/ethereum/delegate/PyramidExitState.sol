pragma solidity 0.8.30;
import {EthereumConfig} from "../EthereumUsdPricing.sol";
import {PyramidTariffState} from "./PyramidTariffState.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

abstract contract PyramidExitState is PyramidTariffState {

    uint256 internal constant ADD_EARNED_FEES = 1;
    struct Rules {uint32 stopBps; uint32 takeBps; uint8 stopPayout; uint8 takePayout;}

    struct Protection {Rules rules; uint256 stopBase; uint256 takeBase;}
    Protection internal protection;
    address transient internal exitOperator;
    uint256 transient internal exitPaid;
    struct ExitOrder {
        bool stop;
        Limits bounds;
        uint256 rootUsdRate;
        uint32 units;
        uint96 maxGasPrice;
        uint256 minOut;
        uint256[2] maxAssetPerNative;
        PoolKey[][2] gasPath;
        PoolKey[][2] payoutPath;
    }
    event ProtectionChanged(uint32 stopBps,uint32 takeBps,uint8 stopPayout,uint8 takePayout,uint256 stopBase,uint256 takeBase);
    event ProtectiveExit(bool indexed stop,uint8 payout,uint256 markUsd,uint256 gasNative,uint256 fee0Used,uint256 fee1Used,uint256 principal0Used,uint256 principal1Used,uint256 paid0,uint256 paid1);

    function _wrapped() internal pure returns(Currency){
        return Currency.wrap(EthereumConfig.WETH);
    }
    function _stable() internal pure returns(Currency){
        return Currency.wrap(EthereumConfig.USDC);
    }
}
