pragma solidity 0.8.30;
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

interface IUsdSource {
    function quoteUsd(address asset) external view returns (uint256 n, uint256 d);
}
interface ISpotPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function factory() external view returns (address);
    function liquidity() external view returns (uint128);
    function slot0() external view returns (uint160);
}

contract ElysiumSpot {
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address public constant PRIMARY = 0x97796D80b6A1db78632f7451196b04f307329EB6;
    address public constant SECOND = 0xD329b88BA62483918c3F6c9421178345cF9EEBc2;
    address public constant THIRD = 0xDa1D723b149736fD1D33373D5596612070c9eFBc;
    uint16 public immutable maxDistanceBps;
    error WrongNetworkOrPool();
    error UnconfirmedSpot();
    error InvalidPrice();

    constructor(uint16 deviationBps) {
        if (block.chainid != 99901 || deviationBps == 0 || deviationBps > 100) revert WrongNetworkOrPool();
        maxDistanceBps = deviationBps;
        _check(PRIMARY, 0xEfd7A089D3057F05189B05f74Ffcf30610c42891);
        _check(SECOND, 0x29cd8852FF040CfE74fb20277A121eD1293AFb41);
        _check(THIRD, 0x1707327F626496A7b5b3872e7E4d2879Df7d7a9f);
    }

    function _check(address pool, address factory) private view {
        ISpotPool p=ISpotPool(pool);
        if (p.token0()!=USDC || p.token1()!=WHYPE || p.factory()!=factory) revert WrongNetworkOrPool();
    }

    function _price(address pool) private view returns (uint160 s, uint256 usdcE18) {
        try ISpotPool(pool).liquidity() returns (uint128 l) {
            if (l==0) return (0,0);
        } catch { return (0,0); }
        try ISpotPool(pool).slot0() returns (uint160 sqrt) {

            if (sqrt <= 1<<56) return (0,0);
            return (sqrt, FullMath.mulDiv(1<<192,1e30,sqrt)/sqrt);
        } catch { return (0,0); }
    }

    function _matches(uint256 a,uint256 b) private view returns (bool) {
        return a!=0 && b!=0 && (a>b?a-b:b-a)*10000 <= a*maxDistanceBps;
    }

    function spot() public view returns (address pool,uint160 sqrtPriceX96,uint256 priceE18) {
        (uint160 s0,uint256 a)=_price(PRIMARY);
        (uint160 s1,uint256 b)=_price(SECOND);
        if (_matches(a,b)) return (PRIMARY,s0,a);
        (,uint256 c)=_price(THIRD);
        if (_matches(a,c)) return (PRIMARY,s0,a);
        if (_matches(b,c)) return (SECOND,s1,b);
        revert UnconfirmedSpot();
    }
}
