pragma solidity 0.8.30;

interface IFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
}

contract EthereumUsdPricing {
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    IFeed constant ETH_USD = IFeed(address(bytes20(hex"5f4ec3df9cbd43714fe2740f5e3616155c5b8419")));
    error PriceUnavailable();

    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {
        if (block.chainid != 1) revert PriceUnavailable();
        if (asset == USDC) return (1e18, 1e6);
        if (asset != address(0) && asset != WETH) revert PriceUnavailable();
        (,int256 price,,,) = ETH_USD.latestRoundData();
        if (ETH_USD.decimals()!=8 || price<=0) revert PriceUnavailable();
        return (uint256(price)*1e10, 1e18);
    }
}
