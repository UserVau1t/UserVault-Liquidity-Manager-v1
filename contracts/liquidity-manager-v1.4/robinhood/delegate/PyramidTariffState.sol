pragma solidity 0.8.30;
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PyramidMath} from "../elysium-v9/PyramidMath.sol";

abstract contract PyramidTariffState {
    address internal owner;
    mapping(address=>address) internal depositOwner;
    address internal keeper;
    address internal reviewer;
    PoolKey internal key;
    PyramidMath.Range internal config;
    PyramidMath.Leg[] internal legs;
    uint160 internal anchor;
    uint160 internal lastRebuild;
    uint256 internal revision;
    uint256 internal lastBlock;
    bool internal closed;
    uint32 internal targetBands;
    uint32 internal triggerDown;
    uint32 internal triggerUp;
    event RebalanceRangeChanged(uint32 lowerBps,uint32 upperBps);
    struct Pair {uint256 x; uint256 y;}
    struct Limits {uint160 low; uint160 high; uint64 deadline; uint256 revision; bytes tariffRoute;}
    Pair internal idle;
    Pair internal fees;
    enum Action {Open,Add,Rebuild,Claim,Convert,Withdraw,SetRange,SetConcentration,Harvest,AutoConvert}
    error Unauthorized();
    error InvalidInput();
    error Stale();
    error NotDue();
    error BadSettlement();
    error NoRoom();
    error Slippage();
    error InsufficientFee();
    event Created(address indexed position,address indexed owner,bytes32 indexed pool);
    event Updated(uint256 indexed revision,Action action,uint160 anchor,uint160 lastRebuild,uint256 legs);
    event Deposited(uint256 amount0,uint256 amount1);
    event Rebuilt(uint160 price,bool recentered);
    event RangeChanged(uint32 down,uint32 up,uint160 anchor);
    event ConcentrationChanged(uint8 nearPct);
    event Paid(uint256 principal0,uint256 principal1,uint256 fee0,uint256 fee1);
    event Automation(address keeper,address reviewer);

    address transient internal tariffPayer;
}
