pragma solidity 0.8.30;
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
    function _wrapped() internal view returns(Currency){
        return Currency.wrap(block.chainid==4663?address(bytes20(hex"0bd7d308f8e1639fab988df18a8011f41eacad73")):address(bytes20(hex"ba876237b0f021a6c6d852d6c26e107997cc5e81")));
    }
    function _stable() internal view returns(Currency){
        if(block.chainid==4663)return Currency.wrap(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
        if(block.chainid==99901)return Currency.wrap(address(bytes20(hex"b47c4c8f73f009cc0c0d3f92b388d13e293f0b65")));
        revert InvalidInput();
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
    function _checkTrigger(bool stop,uint256 value) internal view returns(uint8 mode){
        Protection storage p=protection;
        if(stop){
            mode=p.rules.stopPayout;
            if(mode==0||value>FullMath.mulDiv(p.stopBase,10000-p.rules.stopBps,10000))revert NotDue();
        }else{
            mode=p.rules.takePayout;
            if(mode==0||value<FullMath.mulDivRoundingUp(p.takeBase,10000+uint256(p.rules.takeBps),10000))revert NotDue();
        }
    }
}
