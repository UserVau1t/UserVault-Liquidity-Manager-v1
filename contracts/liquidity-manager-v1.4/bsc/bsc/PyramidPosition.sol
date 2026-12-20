pragma solidity 0.8.30;
import {BscConfig} from "../BscConfig.sol";
import {PyramidAuthority} from "../PyramidAuthority.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams,SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {PyramidMath} from "./PyramidMath.sol";
import {PyramidMath as GridMath} from "../grid/PyramidMath.sol";
import {PyramidFlatTariff} from "../PyramidFlatTariff.sol";
import {PyramidExecutor} from "./PyramidExecutor.sol";

import {PyramidExitState} from "../protected/PyramidExitState.sol";
import {PyramidFeeSettlement} from "../PyramidFeeSettlement.sol";
import {PyramidProtectionLedger} from "../protected/PyramidProtectionLedger.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {PyramidTariffSettlement,IAlignment} from "../protected/PyramidTariffSettlement.sol";

contract PyramidPosition is ReentrancyGuardTransient,PyramidExitState {
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    IPoolManager public immutable manager;
    PyramidMath public immutable planner;
    PyramidExecutor public immutable executor;
    address public immutable factory;
    address public immutable treasury;
    PyramidProtectionLedger public immutable protectionLedger;
    PyramidTariffSettlement private immutable settlement;
    PyramidAuthority public immutable authority;
    address transient private openingPosition;
    constructor(IPoolManager poolManager,PyramidMath math,PyramidProtectionLedger ledger,PyramidAuthority control,PyramidExecutor execution){
        if(block.chainid!=BscConfig.CHAIN||address(poolManager)!=BscConfig.MANAGER||control.factory()!=address(this))revert InvalidInput();
        authority=control;
        if(address(poolManager).code.length==0||address(math).code.length==0||address(ledger).code.length==0)revert InvalidInput();
        protectionLedger=ledger;
        manager=poolManager;planner=math;factory=address(this);settlement=math.settlement();
        treasury=control.treasury();
        if(execution.factory()!=address(this)||execution.authority()!=control||execution.manager()!=poolManager||execution.feeSettlement()!=address(ledger.feeSettlement()))revert InvalidInput();
        executor=execution;
    }

    function sendService(uint256,uint256) external {
        if(msg.sender!=address(this))revert Unauthorized();
        (bool ok,)=address(protectionLedger.feeSettlement()).delegatecall(msg.data);
        if(!ok)revert BadSettlement();
    }
    modifier onlyOwner(){if(msg.sender!=owner)revert Unauthorized();_;}
    receive() external payable {if(msg.sender!=address(manager)&&msg.sender!=Currency.unwrap(_wrapped()))revert Unauthorized();}

    function marketKey() external view returns(PoolKey memory){return key;}
    function snapshot() external view returns(PoolKey memory,PyramidMath.Range memory,PyramidMath.Leg[] memory,
        uint160,uint160,uint160,uint256,Pair memory,Pair memory,bool){
        return(key,config,legs,anchor,lastRebuild,_price(),revision,idle,fees,closed);
    }
    function _price() private view returns(uint160 p){(p,,,)=manager.getSlot0(key.toId());}
    function _pull(Currency c,address payer,address recipient,uint256 amount) private {
        if(amount==0||c.isAddressZero())return;
        uint256 beforeAmount=c.balanceOf(recipient);
        (bool ok,bytes memory data)=Currency.unwrap(c).call(abi.encodeWithSelector(bytes4(0x23b872dd),payer,recipient,amount));
        if(!ok||(data.length!=0&&!abi.decode(data,(bool)))||c.balanceOf(recipient)!=beforeAmount+amount)revert BadSettlement();
    }
    function _fund(PoolKey memory k,address target,Pair memory a) private {
        if(msg.value!=(k.currency0.isAddressZero()?a.x:0)||(a.x==0&&a.y==0))revert InvalidInput();
        _pull(k.currency0,msg.sender,target,a.x);
        _pull(k.currency1,msg.sender,target,a.y);
    }
    function openReferred(address,bytes calldata) external payable returns(address) {
        address target=address(executor);
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p,0,calldatasize())
            let ok := delegatecall(gas(),target,p,calldatasize(),0,0)
            returndatacopy(p,0,returndatasize())
            if iszero(ok) { revert(p,returndatasize()) }
            return(p,returndatasize())
        }
    }
    function open(PoolKey calldata k,PyramidMath.Range calldata r,Pair calldata a,Limits calldata lim,
        address signer,PyramidExecutor.Policy calldata policy) external payable nonReentrant returns(address position){
        return _open(k,r,a,lim,signer,policy);
    }
    function openProtected(PoolKey calldata k,PyramidMath.Range calldata r,Pair calldata a,Limits calldata lim,address signer,PyramidExecutor.Policy calldata policy,Rules calldata rules,uint256 usdRate) external payable nonReentrant returns(address position){
        position=_open(k,r,a,lim,signer,policy);
        Limits memory current=lim;
        current.tariffRoute=protectionLedger.openingEvidence(lim.tariffRoute);
        current.revision=PyramidPosition(payable(position)).revision();
        PyramidPosition(payable(position)).configureProtection(rules,usdRate,current);
    }
    function _open(PoolKey calldata k,PyramidMath.Range calldata r,Pair calldata a,Limits calldata lim,address signer,PyramidExecutor.Policy calldata policy) private returns(address position){
        if(address(this)!=factory||k.currency0>=k.currency1||address(k.hooks)!=address(0)||
           k.tickSpacing!=r.spacing||k.fee>=1000000)revert InvalidInput();
        position=Clones.clone(factory);
        depositOwner[position]=msg.sender;
        _fund(k,position,a);
        openingPosition=position;
        PyramidPosition(payable(position)).initialize{value:msg.value}(msg.sender,k,r,a,lim);
        openingPosition=address(0);
        executor.enroll(position);
        PyramidPosition(payable(position)).configurePaid(signer,policy);
        emit Created(position,msg.sender,PoolId.unwrap(k.toId()));
    }

    function collectOpeningFee(uint256 missing) external {
        if(address(this)!=factory||msg.sender!=openingPosition||missing==0||missing>BscConfig.OPEN_EXIT)revert Unauthorized();
        openingPosition=address(0);
        _pull(planner.tariffCurrency(),depositOwner[msg.sender],treasury,missing);
    }
    function initialize(address user,PoolKey calldata k,PyramidMath.Range calldata r,Pair calldata a,Limits calldata lim)
        external payable nonReentrant {
        if(msg.sender!=factory||address(this)==factory||owner!=address(0))revert Unauthorized();
        owner=user;key=k;config=r;
        _run(Action.Open,a,0,lim);
    }
    function add(bool token0,uint256 amount,Limits calldata lim) external payable onlyOwner nonReentrant {
        Pair memory a=token0?Pair(amount,0):Pair(0,amount);
        _fund(key,address(this),a);
        _run(Action.Add,a,0,lim);
    }

    function addTo(address position,Pair calldata a,Limits calldata lim) external payable nonReentrant {
        if(depositOwner[position]!=msg.sender)revert Unauthorized();
        PyramidPosition target=PyramidPosition(payable(position));
        _fund(target.marketKey(),position,a);
        target.addFunded{value:msg.value}(a,lim);
    }
    function addFunded(Pair calldata a,Limits calldata lim) external payable nonReentrant {
        if(msg.sender!=factory)revert Unauthorized();
        _run(Action.Add,a,0,lim);
    }
    function configurePaid(address signer,PyramidExecutor.Policy calldata policy) external nonReentrant {
        if(closed||(msg.sender!=owner&&(msg.sender!=factory||revision!=1)))revert Unauthorized();
        if(signer!=authority.reviewer()||policy.operator!=address(authority))revert InvalidInput();
        executor.configure(policy);
        keeper=address(executor);reviewer=signer;++revision;
        emit Automation(keeper,signer);
    }

    function reinvest(uint256 amount0,uint256 amount1,uint160 low,uint160 high,uint64 deadline,uint256 rev,bytes calldata route) external paidOnly nonReentrant returns(uint256,uint256){
        Pair memory budget=Pair(amount0,amount1);
        fees.x-=amount0;fees.y-=amount1;
        return abi.decode(_run(Action.Add,budget,ADD_EARNED_FEES,Limits(low,high,deadline,rev,route)),(uint256,uint256));
    }
    modifier paidOnly(){
        if(closed||msg.sender!=address(executor)||keeper!=msg.sender)revert Unauthorized();
        _;
    }
    function work(bool claimFees,uint160 low,uint160 high,uint64 deadline,uint256 rev,uint160 target,bytes calldata route)
        external paidOnly nonReentrant returns(PoolKey memory){

        if(bytes4(route)==bytes4(keccak256("PyramidOpeningValuation")))revert Unauthorized();
        _run(claimFees?Action.Harvest:Action.Rebuild,Pair(0,0),target,Limits(low,high,deadline,rev,route));
        return key;
    }
    function linearRebalanceDue(uint160 price) external view returns(bool){
        if(config.nearPct!=100)return false;
        (bool outer,bool dueNow)=executor.fundedEdge(legs,lastRebuild,price);
        if(outer)return dueNow;
        (,dueNow)=planner.trigger(config,lastRebuild,lastRebuild,price);
        return dueNow;
    }
    function accountClaim(uint256 x,uint256 y) external paidOnly {
        if(protection.stopBase==0&&protection.takeBase==0)return;
        uint160 p=_price();
        Pair memory v=principalAt(p);
        uint256 before0=v.x+idle.x+fees.x;
        uint256 before1=v.y+idle.y+fees.y;
        protectionLedger.record(before0,before1,before0-x,before1-y);
    }

    bytes32 private constant GAS_INPUT_SLOT=keccak256("uservault.pyramid.rebuildGasInput");
    function rebuildGasInput() external view returns(uint256 amount){
        bytes32 slot=GAS_INPUT_SLOT;
        assembly ("memory-safe"){amount:=tload(slot)}
    }
    event RebuildGasFunded(bool indexed first,uint256 feeInput,uint256 principalInput,uint256 nativeCost);

    function fundRebuildGas(bytes calldata) external returns(uint256,uint256){
        if(msg.sender!=address(this)||!_reentrancyGuardEntered())revert Unauthorized();
        return abi.decode(_delegateSettlement(msg.data),(uint256,uint256));
    }
    function takeFee(bool first,uint256 amount) external paidOnly nonReentrant {
        if(amount>(first?fees.x:fees.y))revert InsufficientFee();
        if(first)fees.x-=amount;else fees.y-=amount;
        (first?key.currency0:key.currency1).transfer(msg.sender,amount);
    }
    function setAutoRebalance(bool innerRebalance,bool outerRebalance) external onlyOwner nonReentrant {
        if(closed)revert Stale();
        executor.setRebuild(innerRebalance,outerRebalance);
        ++revision;
        emit Automation(keeper,reviewer);
    }
    function configureProtection(Rules calldata rules,uint256 rootUsdRate,Limits calldata lim) external nonReentrant {
        if(closed||(msg.sender!=owner&&(msg.sender!=factory||revision!=2)))revert Unauthorized();
        if(lim.revision!=revision||lim.deadline<block.timestamp||lim.deadline>block.timestamp+180)revert Stale();
        if(rules.stopBps>=10000||rules.stopPayout>3||rules.takePayout>3||
            (rules.stopPayout==0)!=(rules.stopBps==0)||(rules.takePayout==0)!=(rules.takeBps==0))revert InvalidInput();
        Protection storage cfg=protection;

        bool reset=msg.sender==owner&&rootUsdRate==uint256(keccak256("PyramidResetProtectionBases"));
        bool newStop=rules.stopPayout!=0&&(reset||cfg.rules.stopPayout==0);
        bool newTake=rules.takePayout!=0&&(reset||cfg.rules.takePayout==0);
        if(newStop||newTake){
            if(msg.sender!=factory)_run(Action.Harvest,Pair(0,0),0,lim);else ++revision;
            uint160 p=_price();
            if(p==0||p<lim.low||p>lim.high)revert Slippage();
            Pair memory principal=principalAt(p);
            uint256 mark=protectionLedger.begin(newStop,newTake,lim.tariffRoute);
            uint256 value=_usd(principal.x+idle.x+fees.x,principal.y+idle.y+fees.y,mark);
            if(value==0)revert InvalidInput();
            if(newStop)cfg.stopBase=value;
            if(newTake)cfg.takeBase=value;
        }else ++revision;
        if(rules.stopPayout==0)delete cfg.stopBase;
        if(rules.takePayout==0)delete cfg.takeBase;
        cfg.rules=rules;
        emit ProtectionChanged(rules.stopBps,rules.takeBps,rules.stopPayout,rules.takePayout,cfg.stopBase,cfg.takeBase);
        emit Automation(keeper,reviewer);
    }
    function protectiveClose(ExitOrder calldata order,bytes calldata) external nonReentrant returns(uint256 payout){
        uint256 startGas=gasleft();
        uint64 generation=authority.check(msg.sender);
        if(keeper!=address(executor)||closed)revert Unauthorized();
        (bool ok,bytes memory checked)=address(protectionLedger).staticcall(msg.data);
        if(!ok)assembly ("memory-safe"){revert(add(checked,32),mload(checked))}
        bytes memory settlementData;
        (protection.stopBase,protection.takeBase,settlementData)=abi.decode(checked,(uint256,uint256,bytes));
        ++revision;
        exitOperator=msg.sender;
        manager.unlock(settlementData);
        payout=exitPaid;
        delete exitOperator;delete exitPaid;
        authority.reimburse{value:uint256(order.units)*tx.gasprice}(address(this),msg.sender,generation,startGas-gasleft());
        if(!closed||legs.length!=0||idle.x+idle.y+fees.x+fees.y!=0)revert BadSettlement();
        emit Updated(revision,Action.Withdraw,anchor,lastRebuild,0);
    }
    function rebalance(Limits calldata lim) external onlyOwner nonReentrant {
        _run(Action.Rebuild,Pair(0,0),0,lim);
    }

    function rebalanceNow(uint32 down,uint32 up,uint8 nearPct,uint32 lowerBps,uint32 upperBps,Limits calldata lim) external onlyOwner nonReentrant {

        _run(Action.SetRange,Pair(down,up),uint256(upperBps)<<40|uint256(lowerBps)<<8|nearPct,lim);
    }
    function claim(bool convert,uint256 minOut,Limits calldata lim) external onlyOwner nonReentrant {
        _run(convert?Action.Convert:Action.Claim,Pair(0,0),minOut,lim);
    }

    function withdraw(uint16 bps,Pair calldata minimum,Limits calldata lim) external onlyOwner nonReentrant {
        if(bps==0||bps>10000)revert InvalidInput();
        _run(Action.Withdraw,minimum,bps,lim);
    }
    function _run(Action op,Pair memory a,uint256 arg,Limits memory lim) private returns(bytes memory result){
        if(closed||lim.revision!=revision||block.timestamp>lim.deadline)revert Stale();
        if(bytes4(lim.tariffRoute)==bytes4(keccak256("PyramidOpeningValuation")))lim.tariffRoute=protectionLedger.acceptFundingRoute(lim.tariffRoute);
        uint160 p=_price();
        if(p==0||lim.low==0||p<lim.low||p>lim.high)revert Slippage();
        ++revision;
        tariffPayer=msg.sender==address(executor)?address(0):owner;
        result=manager.unlock(abi.encode(op,a,arg,p,lim));
        tariffPayer=address(0);
        if(key.currency0.balanceOfSelf()<idle.x+fees.x||key.currency1.balanceOfSelf()<idle.y+fees.y)revert BadSettlement();
        emit Updated(revision,op,anchor,lastRebuild,legs.length);
    }

    function principalAt(uint160 p) public view returns(Pair memory total){
        (total.x,total.y)=planner.principal(legs,p);
    }
    function unlockCallback(bytes calldata data) external returns(bytes memory){
        if(msg.sender!=address(manager)||!_reentrancyGuardEntered())revert Unauthorized();
        IPositionRevenue(treasury).mark(address(this));
        bytes memory result=_delegateSettlement(abi.encodeCall(settlement.process,(data,manager,IAlignment(address(executor)),treasury)));
        IPositionRevenue(treasury).mark(address(this));
        return result;
    }
    function _delegateSettlement(bytes memory callData) private returns(bytes memory){
        (bool ok,bytes memory reason)=address(settlement).delegatecall(callData);
        if(!ok){assembly("memory-safe"){revert(add(reason,32),mload(reason))}}
        return reason;
    }
}

interface IPositionRevenue {function mark(address pos) external;}
