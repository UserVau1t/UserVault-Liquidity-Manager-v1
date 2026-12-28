pragma solidity 0.8.30;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

interface IProtocolFee {
    function protocolFeeBps() external view returns(uint16);
    function updateProtocolFee(uint16 bps) external;
}

library ProtocolFee {
    uint16 internal constant MAX_BPS=1500;
    uint16 internal constant STEP_BPS=50;

    function fee(uint256 gross,uint16 bps) internal pure returns(uint256) {
        return FullMath.mulDiv(gross,bps,10000);
    }

    function net(uint256 gross,uint16 bps) internal pure returns(uint256) {
        return gross-fee(gross,bps);
    }

    function reinvestFee(uint256 used,uint256 budget,uint16 bps) internal pure returns(uint256) {
        uint256 charge=FullMath.mulDiv(used,bps,10000-bps);
        uint256 cap=fee(budget,bps);
        return charge>cap?cap:charge;
    }
}
