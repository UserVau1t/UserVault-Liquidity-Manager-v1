pragma solidity 0.8.30;
import {EthereumConfig} from "./EthereumUsdPricing.sol";

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PyramidReviewer} from "./PyramidReviewer.sol";

interface IManagedPosition {
    function executor() external view returns(address);
    function recovery() external view returns(address);
}

import {ProtocolFee,IProtocolFee} from "./ProtocolFee.sol";
import {PyramidFeeReserve} from "./PyramidFeeReserve.sol";
contract PyramidAuthority is Ownable2Step, Pausable, PyramidFeeReserve {
    function _feeConfig() internal view override returns(address,PyramidReviewer,bytes32){
        return (factory,PyramidReviewer(reviewer),cloneHash);
    }
    function _authorizeConversion(uint64 generation) internal view override whenNotPaused {
        if(msg.sender!=keeper||epoch!=generation) revert InactiveKeeper();
    }
    address public immutable factory;

    struct Budget {uint64 start; uint192 used;}
    mapping(address=>Budget) public budget;

    uint256 public maxCharge;
    uint16 private constant MAX_EXIT_CLAIM_CONVERSION_BPS = 2000;
    struct ExecutionLimits {
        uint16 exitSlip;
        uint16 autoSlip;
        uint16 treasurySlip;
        uint16 fundingSlip;
        uint16 conversion;
        uint16[4] rebalance;
    }
    ExecutionLimits private limits;
    event ExecutionLimitsChanged(uint64 indexed generation,uint256 perOperation,ExecutionLimits terms);
    function executionLimits() external view returns(ExecutionLimits memory,uint256,uint64) {
        return (limits,maxCharge,epoch);
    }
    function conversionBps() public view override returns(uint256){return limits.conversion;}
    function setExecutionLimits(ExecutionLimits calldata terms,uint256 perOperation) external onlyOwner {
        if(perOperation==0||perOperation>type(uint128).max||
           terms.exitSlip>MAX_EXIT_CLAIM_CONVERSION_BPS||terms.autoSlip>MAX_EXIT_CLAIM_CONVERSION_BPS||
           terms.conversion>MAX_EXIT_CLAIM_CONVERSION_BPS||terms.treasurySlip>=10000||terms.fundingSlip>=10000)
            revert BudgetExceeded();
        for(uint256 i;i<4;++i){
           if(terms.rebalance[i]>=10000||(i!=0&&terms.rebalance[i]<terms.rebalance[i-1]))revert BudgetExceeded();
        }
        limits=terms;
        maxCharge=perOperation;
        _invalidate();
        emit ExecutionLimitsChanged(epoch,perOperation,terms);
    }
    uint256 public immutable daily;
    error BudgetExceeded();
    address public immutable reviewer;
    bytes32 private immutable cloneHash;
    address public keeper;
    uint64 public epoch = 1;
    uint16 public constant MAX_PROTOCOL_FEE_BPS=ProtocolFee.MAX_BPS;
    uint16 public constant PROTOCOL_FEE_STEP_BPS=ProtocolFee.STEP_BPS;
    error InvalidProtocolFee();
    event ProtocolFeeChanged(uint16 previousBps,uint16 newBps);

    function protocolFeeBps() public view returns(uint16) {
        return IProtocolFee(IManagedPosition(factory).recovery()).protocolFeeBps();
    }

    function setProtocolFeeBps(uint16 next) external onlyOwner {
        if(next>MAX_PROTOCOL_FEE_BPS||next%PROTOCOL_FEE_STEP_BPS!=0)revert InvalidProtocolFee();
        IProtocolFee fees=IProtocolFee(IManagedPosition(factory).recovery());
        uint16 previous=fees.protocolFeeBps();
        if(next==previous)return;
        fees.updateProtocolFee(next);
        _invalidate();
        emit ProtocolFeeChanged(previous,next);
    }
    uint256 public maxPrice;
    event GasLimitsChanged(uint64 indexed generation,uint256 priceLimit,uint256 perOperation);

    function setGasLimits(uint256 priceLimit,uint256 perOperation) external onlyOwner {
        if(priceLimit==0||priceLimit>type(uint96).max||perOperation==0||perOperation>type(uint128).max)
            revert BudgetExceeded();
        maxPrice=priceLimit;
        maxCharge=perOperation;
        _invalidate();
        emit GasLimitsChanged(epoch,priceLimit,perOperation);
    }
    error RoleConflict();
    error InactiveKeeper();
    error InvalidSettlement();
    error GasQuoteExceeded(uint256 quoted,uint256 ceiling);
    event KeeperChanged(address indexed previous,address indexed current,uint64 epoch);
    event EpochChanged(uint64 epoch);
    event GasSettled(address indexed position,address indexed caller,uint256 ceiling,uint256 paid);

    address public immutable treasury;
    constructor(address expectedFactory,address multisig,address initialKeeper,address feeTreasury,
        uint256 priceLimit,uint256 actionLimit,uint256 dayLimit) Ownable(multisig) {
        if(expectedFactory==address(0)||multisig==expectedFactory)revert RoleConflict();
        if(block.chainid!=EthereumConfig.CHAIN||feeTreasury==address(0)||feeTreasury==initialKeeper||feeTreasury==expectedFactory||feeTreasury==address(this))revert RoleConflict();
        treasury=feeTreasury;
        if(priceLimit==0||priceLimit>type(uint96).max||actionLimit==0||actionLimit>type(uint128).max||dayLimit!=0)revert BudgetExceeded();
        factory=expectedFactory;
        reviewer=address(new PyramidReviewer());
        maxPrice=priceLimit;
        maxCharge=actionLimit;
        limits=ExecutionLimits(1000,100,50,50,1500,[uint16(50),200,500,1000]);
        daily=dayLimit;
        cloneHash=keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73",expectedFactory,hex"5af43d82803e903d91602b57fd5bf3"));
        _validate(initialKeeper);
        keeper=initialKeeper;
        _pause();
        emit KeeperChanged(address(0),initialKeeper,epoch);
    }
    function _validate(address candidate) private view {
        if(candidate==address(0)||candidate==owner()||candidate==pendingOwner()||candidate==reviewer||
            candidate==treasury||candidate==factory||candidate==address(this)||candidate==keeper) revert RoleConflict();
    }
    function status() external view returns(address,bool,uint64) {return (keeper,paused(),epoch);}
    function _invalidate() private {emit EpochChanged(++epoch);}
    function setKeeper(address next) external onlyOwner {
        _validate(next);
        address old=keeper;
        keeper=next;
        _invalidate();
        emit KeeperChanged(old,next,epoch);
    }
    function revokeKeeper() external onlyOwner {
        address old=keeper;
        if(old==address(0)) revert InactiveKeeper();
        delete keeper;
        if(!paused()) _pause();
        _invalidate();
        emit KeeperChanged(old,address(0),epoch);
    }
    function pause() external onlyOwner {_pause();_invalidate();}
    function resume() external onlyOwner {
        if(keeper==address(0)) revert InactiveKeeper();
        _unpause();
        _invalidate();
    }
    function transferOwnership(address next) public override onlyOwner {

        if(next!=address(0)) _validate(next);
        super.transferOwnership(next);
    }
    function renounceOwnership() public pure override {revert RoleConflict();}
    function check(address caller) external view whenNotPaused returns(uint64) {
        if(caller==address(0)||caller!=keeper) revert InactiveKeeper();
        return epoch;
    }
    function scope(bytes32 digest) external view returns(bytes32) {
        return keccak256(abi.encode(digest,address(this),epoch));
    }

    function reimburse(address position,address caller,uint64 generation,uint256 measured)
        external payable nonReentrant whenNotPaused returns(uint256 paid)
    {
        if(caller!=keeper||generation!=epoch||caller==address(0)) revert InactiveKeeper();
        if(position.codehash!=cloneHash||(msg.sender!=position&&msg.sender!=IManagedPosition(factory).executor()))
            revert InvalidSettlement();
        uint256 beforeCheck=gasleft();
        if(tx.gasprice>maxPrice||msg.value==0||msg.value>maxCharge)revert BudgetExceeded();
        Budget memory b=budget[position];
        if(block.timestamp>=uint256(b.start)+1 days)b=Budget(uint64(block.timestamp),0);

        b.used+=uint192(msg.value);
        budget[position]=b;
        measured+=beforeCheck-gasleft();

        uint256 intrinsic=caller==tx.origin&&caller.code.length==0?21000:0;
        uint256 maximum=(measured+intrinsic+2*9000)*tx.gasprice;

        if(msg.value>maximum) revert GasQuoteExceeded(msg.value,maximum);
        paid=msg.value;
        Currency.wrap(address(0)).transfer(caller,paid);
        if(paused()||generation!=epoch) revert InactiveKeeper();
        emit GasSettled(position,caller,maximum,paid);
    }
}
