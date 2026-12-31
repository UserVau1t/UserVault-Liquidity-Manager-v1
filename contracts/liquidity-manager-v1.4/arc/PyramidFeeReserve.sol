pragma solidity 0.8.30;
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {PyramidReviewer} from "./PyramidReviewer.sol";
import {FeeShares} from "./FeeShares.sol";

interface IFeeFactory {
    function manager() external view returns(IPoolManager);
    function treasury() external view returns(address);
    function executor() external view returns(address);
    function feeSettlement() external view returns(address);
}
interface IFeeRouter {
    function routeUnlocked(IPoolManager,PoolKey[] calldata,Currency,Currency,uint256,bool,bool,address) external returns(uint256);
}

abstract contract PyramidFeeReserve is ReentrancyGuardTransient {
    struct Due {address position; address token; uint256 amount;}
    Due[] private unpaid;
    mapping(bytes32=>uint256) private slotPlusOne;
    bytes32 transient private expectedCallback;
    error InvalidFee();
    event FeeQueued(address indexed position,address indexed token,uint256 amount);
    event FeeConverted(address indexed position,address indexed token,uint256 spent,uint256 received);
    function _feeConfig() internal view virtual returns(address,PyramidReviewer,bytes32);
    function _authorizeConversion(uint64 generation) internal view virtual;
    function conversionBps() public view virtual returns(uint256);
    receive() external payable {}
    function feePage(uint256 start,uint256 size) external view returns(uint256 total,Due[] memory items) {
        total=unpaid.length;
        if(size>64) revert InvalidFee();
        if(start>=total) return(total,new Due[](0));
        if(size>total-start) size=total-start;
        items=new Due[](size);
        for(uint256 i;i<size;++i) items[i]=unpaid[start+i];
    }
    function recordFee(address position,address token,uint256 amount) external {
        (address factory,,bytes32 cloneHash)=_feeConfig();
        if(position.codehash!=cloneHash||amount==0||
          (msg.sender!=position&&msg.sender!=IFeeFactory(factory).executor())) revert InvalidFee();
        bytes32 key=keccak256(abi.encode(position,token));
        uint256 index=slotPlusOne[key];
        if(index==0){
            unpaid.push(Due(position,token,amount));
            slotPlusOne[key]=unpaid.length;
        }else unpaid[index-1].amount+=amount;
        if(token!=address(0))FeeShares.record(token,position,amount);
        IConversionRevenue(IFeeFactory(factory).treasury()).queueFee(position,token,amount);
        emit FeeQueued(position,token,amount);
    }
    function convertFee(address position,address token,uint256 quantity,uint256 minStable,
        uint64 expiry,uint64 generation,PoolKey[] calldata path) external nonReentrant returns(uint256 result) {
        _authorizeConversion(generation);
        (address factory,PyramidReviewer reviewer,)=_feeConfig();
        address stable=reviewer.stable();
        bytes32 key=keccak256(abi.encode(position,token));
        uint256 index=slotPlusOne[key];
        if(index==0||token==stable||quantity==0||quantity>unpaid[index-1].amount||
           minStable==0||expiry<block.timestamp||expiry>block.timestamp+120||path.length<1||path.length>2) revert InvalidFee();
        uint256[2] memory rates=reviewer.rates(position,token,stable);
        address treasury=IFeeFactory(factory).treasury();
        IConversionRevenue(treasury).mark(position);
        uint256 beforeUsd=Currency.wrap(stable).balanceOf(treasury);
        uint256 beforeAsset=Currency.wrap(token).balanceOfSelf();
        uint256 sold=token==address(0)?quantity:
            FeeShares.redeem(token,position,quantity,unpaid[index-1].amount,beforeAsset);
        uint256 fair=FullMath.mulDiv(sold,rates[0],rates[1]);
        if(fair==0)revert InvalidFee();
        bytes memory payload=abi.encode(token,sold,path);
        expectedCallback=keccak256(payload);
        IFeeFactory(factory).manager().unlock(payload);
        result=Currency.wrap(stable).balanceOf(treasury)-beforeUsd;
        if(expectedCallback!=0||result<minStable||result<fair-FullMath.mulDiv(fair,conversionBps(),10000)||
           Currency.wrap(token).balanceOfSelf()<beforeAsset-sold)revert InvalidFee();
        _authorizeConversion(generation);
        unpaid[index-1].amount-=quantity;
        if(unpaid[index-1].amount==0){
            if(index!=unpaid.length){
                Due memory last=unpaid[unpaid.length-1];
                unpaid[index-1]=last;
                slotPlusOne[keccak256(abi.encode(last.position,last.token))]=index;
            }
            unpaid.pop();
            delete slotPlusOne[key];
        }
        IConversionRevenue(treasury).finishConversion(position,token,quantity,result);
        emit FeeConverted(position,token,sold,result);
    }
    function unlockCallback(bytes calldata payload) external returns(bytes memory) {
        (address factory,PyramidReviewer reviewer,)=_feeConfig();
        IPoolManager manager=IFeeFactory(factory).manager();
        if(msg.sender!=address(manager)||expectedCallback==0||expectedCallback!=keccak256(payload)) revert InvalidFee();
        delete expectedCallback;
        (address token,uint256 quantity,PoolKey[] memory path)=abi.decode(payload,(address,uint256,PoolKey[]));
        address module=IFeeFactory(IFeeFactory(factory).executor()).feeSettlement();
        (bool ok,bytes memory ret)=module.delegatecall(abi.encodeCall(IFeeRouter.routeUnlocked,
            (manager,path,Currency.wrap(token),Currency.wrap(reviewer.stable()),quantity,true,false,IFeeFactory(factory).treasury())));
        if(!ok||ret.length!=32) revert InvalidFee();
        return ret;
    }
}

interface IConversionRevenue {
    function mark(address pos) external;
    function queueFee(address position,address token,uint256 amount) external;
    function finishConversion(address position,address token,uint256 quantity,uint256 result) external;
}
