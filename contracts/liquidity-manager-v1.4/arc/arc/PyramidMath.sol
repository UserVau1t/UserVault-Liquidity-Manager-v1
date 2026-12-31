pragma solidity 0.8.30;
import {PyramidStaticMath} from "../protected/PyramidStaticMath.sol";
import {PyramidFlatTariff} from "../PyramidFlatTariff.sol";
import {PyramidTariffSettlement} from "../protected/PyramidTariffSettlement.sol";
contract PyramidMath is PyramidStaticMath,PyramidFlatTariff {
    PyramidTariffSettlement public immutable settlement=new PyramidTariffSettlement();
}
