pragma solidity 0.8.30;

interface IFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
}

contract BaseUsdPricing {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    IFeed constant ETH_USD = IFeed(address(bytes20(hex"71041dddad3595f9ced3dccfbe3d1f4b0a16bb70")));
    error PriceUnavailable();

    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {
        if (block.chainid != 8453) revert PriceUnavailable();
        if (asset == USDC) return (1e18, 1e6);
        if (asset != address(0) && asset != WETH) revert PriceUnavailable();
        (,int256 price,,,) = ETH_USD.latestRoundData();
        if (ETH_USD.decimals()!=8 || price<=0) revert PriceUnavailable();
        return (uint256(price)*1e10, 1e18);
    }
}
