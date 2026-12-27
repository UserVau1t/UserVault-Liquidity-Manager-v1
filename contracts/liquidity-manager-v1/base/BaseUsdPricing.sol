pragma solidity 0.8.30;

library BaseConfig {
    uint256 internal constant CHAIN = 8453;
    address internal constant MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant ETH_USD = address(bytes20(hex"71041dddad3595f9ced3dccfbe3d1f4b0a16bb70"));
    uint256 internal constant USD_RATE = 1e30;
    uint256 internal constant OPEN_EXIT = 200_000;
    uint256 internal constant REBUILD = 300_000;
}

interface IBaseToken {
    function decimals() external view returns (uint8);
}

interface IBaseFeed is IBaseToken {
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
    function description() external view returns (string memory);
}

contract BaseUsdPricing {
    error PriceUnavailable();

    constructor() {
        if (block.chainid != BaseConfig.CHAIN || IBaseToken(BaseConfig.WETH).decimals()!=18 ||
            IBaseToken(BaseConfig.USDC).decimals()!=6) revert PriceUnavailable();
        if (keccak256(bytes(IBaseFeed(BaseConfig.ETH_USD).description()))!=keccak256("ETH / USD"))
            revert PriceUnavailable();
    }

    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {
        if (asset == BaseConfig.USDC) return (1e18, 1e6);
        if (asset != address(0) && asset != BaseConfig.WETH) revert PriceUnavailable();
        IBaseFeed feed=IBaseFeed(BaseConfig.ETH_USD);
        (uint80 round,int256 answer,,uint256 updated,uint80 answered)=feed.latestRoundData();
        if (feed.decimals()!=8 || round==0 || answered<round || answer<=0 ||
            updated==0 || updated>block.timestamp || block.timestamp-updated>86400) revert PriceUnavailable();
        return (uint256(answer)*1e10, 1e18);
    }
}
