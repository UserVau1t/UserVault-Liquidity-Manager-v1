pragma solidity 0.8.30;

library BscConfig {
    uint256 internal constant CHAIN = 56;
    address internal constant MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant BNB_USD = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE;
    address internal constant USDT_USD = 0xB97Ad0E74fa7d920791E90258A6E2085088b4320;

    uint256 internal constant OPEN_EXIT = 0.2 ether;
    uint256 internal constant REBUILD = 0.3 ether;
}

interface IPriceFeedBsc {
    function latestRoundData() external view returns (uint80,int256,uint256,uint256,uint80);
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
}

interface IBscToken {
    function decimals() external view returns (uint8);
}

contract BscPricing {
    error InvalidRoot();
    constructor() {
        if (block.chainid != BscConfig.CHAIN || IBscToken(BscConfig.WBNB).decimals()!=18 ||
            IBscToken(BscConfig.USDT).decimals()!=18) revert InvalidRoot();
        if (keccak256(bytes(IPriceFeedBsc(BscConfig.BNB_USD).description()))!=keccak256("BNB / USD") ||
            keccak256(bytes(IPriceFeedBsc(BscConfig.USDT_USD).description()))!=keccak256("USDT / USD")) revert InvalidRoot();
    }
    function quoteUsd(address asset) external view returns (uint256 n, uint256 d) {
        bool native = asset==address(0) || asset==BscConfig.WBNB;
        if (!native && asset!=BscConfig.USDT) revert InvalidRoot();
        IPriceFeedBsc feed=IPriceFeedBsc(native?BscConfig.BNB_USD:BscConfig.USDT_USD);
        (uint80 round,int256 answer,,uint256 updated,uint80 answered)=feed.latestRoundData();
        if (feed.decimals()!=8 || round==0 || answered<round || answer<=0 ||
            updated==0 || updated>block.timestamp || block.timestamp-updated>86400) revert InvalidRoot();
        return (uint256(answer),1e8);
    }
}
