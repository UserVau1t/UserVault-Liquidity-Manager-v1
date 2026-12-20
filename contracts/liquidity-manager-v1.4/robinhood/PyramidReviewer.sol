pragma solidity 0.8.30;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

interface IReviewPosition {

    function exitRules() external view returns(uint32,uint32,uint8,uint8,uint256,uint256);
    function protectionLedger() external view returns(address);
    function marketKey() external view returns(PoolKey memory);
}
interface IPositionRates { function assetRate(address position,address token) external view returns(uint256); }
interface IUsdAdapter { function quoteUsd(address asset) external view returns(uint256,uint256); }

interface IConversionLimits {function conversionBps() external view returns(uint256);}
contract PyramidReviewer {
    IConversionLimits public immutable controller=IConversionLimits(msg.sender);
    address public immutable stable;
    address public immutable wrapped;
    address public immutable pricing;
    address private constant ADAPTER=address(bytes20(hex"fdc0f76f423e848609188c5a22ea9ce4698bae78"));
    function CONVERSION_BPS() external view returns(uint256){return controller.conversionBps();}
    error InvalidFeed();
    error MarkUnavailable();
    error RateLimit();
    error NotDue();

    constructor(address elysiumPricing) {
        bool ely=block.chainid==99901;
        if(!ely&&(block.chainid!=4663||elysiumPricing!=address(0)))revert InvalidFeed();
        address source=ely?elysiumPricing:ADAPTER;
        if(source.code.length==0)revert InvalidFeed();
        pricing=source;
        stable=ely?address(bytes20(hex"b47c4c8f73f009cc0c0d3f92b388d13e293f0b65")):address(bytes20(hex"5fc5360d0400a0fd4f2af552add042d716f1d168"));
        wrapped=ely?address(bytes20(hex"ba876237b0f021a6c6d852d6c26e107997cc5e81")):address(bytes20(hex"0bd7d308f8e1639fab988df18a8011f41eacad73"));
        rootRate(address(0));
        rootRate(stable);
    }

    function rootRate(address asset) public view returns(uint256 value) {
        if(asset==wrapped)asset=address(0);
        if(asset!=address(0)&&asset!=stable)revert InvalidFeed();
        (uint256 n,uint256 d)=IUsdAdapter(pricing).quoteUsd(asset);
        if(d==0)revert MarkUnavailable();
        value=FullMath.mulDiv(n,1 ether,d);
        if(value==0||value>type(uint120).max)revert MarkUnavailable();
    }

    function _rate(address p,address token) private view returns(uint256 value){
        if(token==address(0)||token==wrapped||token==stable)return rootRate(token);
        value=IPositionRates(IReviewPosition(p).protectionLedger()).assetRate(p,token);
        if(value==0||value>type(uint240).max)revert MarkUnavailable();
    }
    function rates(address p,address a,address b) public view returns(uint256[2] memory v){
        v=[_rate(p,a),_rate(p,b)];
    }
    function _marks(address p) private view returns(uint256[2] memory){
        PoolKey memory k=IReviewPosition(p).marketKey();
        return rates(p,Currency.unwrap(k.currency0),Currency.unwrap(k.currency1));
    }

    function externalMarket(address p,uint160 live,uint160 target) external view {
        if(live==0||uint256(target)*10000<uint256(live)*9990||uint256(target)*10000>uint256(live)*10010)revert RateLimit();
        uint256[2] memory v=_marks(p);
        uint256 s=live;
        uint256 implied=s<=type(uint128).max?FullMath.mulDiv(v[1],s*s,1<<192):
            FullMath.mulDiv(v[1],FullMath.mulDiv(s,s,1<<64),1<<128);
        if(implied<FullMath.mulDiv(v[0],9500,10000)||implied>FullMath.mulDiv(v[0],10500,10000))revert RateLimit();
    }
    function gasConversion(address p,address token,uint256 amount,uint256 gasValue) external view {
        if(token==address(0)||token==wrapped){if(amount!=gasValue)revert RateLimit();return;}
        uint256 fair=FullMath.mulDivRoundingUp(gasValue,rootRate(address(0)),_rate(p,token));
        if(amount>FullMath.mulDiv(fair,10000+controller.conversionBps(),10000))revert RateLimit();
    }

    function checkFlat(address p,uint256 charge,uint256 x,uint256 y) external view {
        PoolKey memory k=IReviewPosition(p).marketKey();
        address a=Currency.unwrap(k.currency0);
        address b=Currency.unwrap(k.currency1);
        if(a==stable){charge-=x;x=0;}
        if(b==stable){charge-=y;y=0;}
        if(charge==0){if(x!=0||y!=0)revert RateLimit();return;}
        if((x==0)==(y==0))revert RateLimit();
        uint256 fair=FullMath.mulDivRoundingUp(charge,rootRate(stable),_rate(p,x!=0?a:b));
        if(x+y>FullMath.mulDiv(fair,10000+controller.conversionBps(),10000))revert RateLimit();
    }
    function _unpack(uint128 packed) private pure returns(uint256) {
        uint256 m=uint120(packed);
        uint256 shift=packed>>120;
        if(m==0||shift>136||(shift!=0&&m<(1<<119)))revert MarkUnavailable();
        return m<<shift;
    }

    function checkTrigger(bool stop,uint256 a,uint256 b,uint256 mark) external view returns(uint256 value,uint8 mode){
        (uint32 down,uint32 up,uint8 sl,uint8 tp,uint256 baseSL,uint256 baseTP)=IReviewPosition(msg.sender).exitRules();
        value=FullMath.mulDiv(a,_unpack(uint128(mark>>128)),1 ether)+FullMath.mulDiv(b,_unpack(uint128(mark)),1 ether);
        mode=stop?sl:tp;
        if(mode==0||(stop?value>FullMath.mulDiv(baseSL,10000-down,10000):
            value<FullMath.mulDivRoundingUp(baseTP,10000+uint256(up),10000)))revert NotDue();
    }

    function checkExit(address p,uint256[2] calldata net,address target,uint256 out) external view {
        if(target!=stable&&target!=address(0))revert RateLimit();
        PoolKey memory k=IReviewPosition(p).marketKey();
        address a=Currency.unwrap(k.currency0);
        address b=Currency.unwrap(k.currency1);
        uint256 unchanged;
        if(a==target||(target==address(0)&&a==wrapped))unchanged=net[0];
        if(b==target||(target==address(0)&&b==wrapped))unchanged+=net[1];
        if(out<unchanged||(out==unchanged&&net[0]+net[1]>unchanged))revert RateLimit();
    }
}
