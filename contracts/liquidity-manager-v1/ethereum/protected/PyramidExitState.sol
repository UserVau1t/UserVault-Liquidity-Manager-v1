pragma solidity 0.8.30;
import {EthereumConfig} from "../EthereumUsdPricing.sol";
import {PyramidTariffState} from "../PyramidTariffState.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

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
    function exitRules() external view returns(Protection memory){return protection;}
    function _wrapped() internal pure returns(Currency){
        return Currency.wrap(EthereumConfig.WETH);
    }

    function _unpackRate(uint128 encoded) private pure returns(uint256){
        uint256 mantissa=uint120(encoded);
        uint256 shift=encoded>>120;
        if(mantissa==0||shift>136||(shift!=0&&mantissa<(1<<119)))revert InvalidInput();
        return mantissa<<shift;
    }
    function _usd(uint256 a,uint256 b,uint256 mark) internal pure returns(uint256){
        return (a==0?0:FullMath.mulDiv(a,_unpackRate(uint128(mark>>128)),1 ether))
             + (b==0?0:FullMath.mulDiv(b,_unpackRate(uint128(mark)),1 ether));
    }
}
