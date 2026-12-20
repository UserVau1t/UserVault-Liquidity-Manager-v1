pragma solidity 0.8.30;
import {ElysiumSpot, IUsdSource} from "./ElysiumSpot.sol";

contract ElysiumUsdcPricing is ElysiumSpot, IUsdSource {
    uint256 public constant USDC_USD_E18 = 1 ether;

    constructor(uint16 deviationBps) ElysiumSpot(deviationBps) {
        spot();
    }

    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {

        if (asset == USDC) return (USDC_USD_E18, 1e6);
        if (asset != address(0) && asset != WHYPE) revert InvalidPrice();
        (,,uint256 priceE18) = spot();
        if (priceE18 == 0 || priceE18 > type(uint120).max) revert InvalidPrice();
        return (priceE18, 1 ether);
    }
}
