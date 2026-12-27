pragma solidity 0.8.30;

library EthereumConfig {
    uint256 internal constant CHAIN = 1;
    address internal constant MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant ETH_USD = address(bytes20(hex"5f4ec3df9cbd43714fe2740f5e3616155c5b8419"));
    uint256 internal constant USD_RATE = 1e30;
    uint256 internal constant OPEN_EXIT = 200_000;
    uint256 internal constant REBUILD = 300_000;
}

interface IEthereumToken {
    function decimals() external view returns (uint8);
}

interface IEthereumFeed is IEthereumToken {
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
    function description() external view returns (string memory);
}

contract EthereumUsdPricing {
    error PriceUnavailable();

    constructor() {
        if (block.chainid != EthereumConfig.CHAIN || IEthereumToken(EthereumConfig.WETH).decimals()!=18 ||
            IEthereumToken(EthereumConfig.USDC).decimals()!=6) revert PriceUnavailable();
        if (keccak256(bytes(IEthereumFeed(EthereumConfig.ETH_USD).description()))!=keccak256("ETH / USD"))
            revert PriceUnavailable();
    }

    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {
        if (asset == EthereumConfig.USDC) return (1e18, 1e6);
        if (asset != address(0) && asset != EthereumConfig.WETH) revert PriceUnavailable();
        IEthereumFeed feed=IEthereumFeed(EthereumConfig.ETH_USD);
        (uint80 round,int256 answer,,uint256 updated,uint80 answered)=feed.latestRoundData();
        if (feed.decimals()!=8 || round==0 || answered<round || answer<=0 ||
            updated==0 || updated>block.timestamp || block.timestamp-updated>86400) revert PriceUnavailable();
        return (uint256(answer)*1e10, 1e18);
    }
}
