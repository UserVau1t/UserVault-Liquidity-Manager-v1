pragma solidity 0.8.30;
import {PyramidReviewer,PyramidAuthority} from "../PyramidAuthority.sol";
import {PyramidMath as GridMath} from "../elysium-v9/PyramidMath.sol";
import {PyramidFeeSettlement,IFeePosition} from "../PyramidFeeSettlement.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

library PyramidFees { error UnsupportedChain(); }
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
interface ISpotMarket {
 function token0() external view returns(address);
 function token1() external view returns(address);
 function getReserves() external view returns(uint112,uint112,uint32);
 function slot0() external view returns(uint160,int24,uint16,uint16,uint16,uint8,bool);
 function liquidity() external view returns(uint128);
}
interface IPyramidWork {
    function snapshot() external view returns(PoolKey memory, GridMath.Range memory, GridMath.Leg[] memory, uint160, uint160, uint160);
    function planner() external view returns(GridMath);
    function marketKey() external view returns(PoolKey memory);
    function owner() external view returns(address);
    function reviewer() external view returns(address);
    function rebuildGasInput() external view returns(uint256);
    function work(bool claim,uint160 low,uint160 high,uint64 deadline,uint256 revision,uint160 target,bytes calldata route) external returns(PoolKey memory);
    function fees() external view returns(uint256,uint256);
    function accountClaim(uint256 x,uint256 y) external;
    function takeFee(bool first,uint256 amount) external;
    function reinvest(uint256 amount0,uint256 amount1,uint160 low,uint160 high,uint64 deadline,uint256 rev,bytes calldata route) external;
}

contract PyramidExecutor is ReentrancyGuard {
    struct Policy {
        address operator;
        bool innerRebalance;
        uint8 mode;
        uint128 thresholdUsd;
        uint128 maxNative;
        uint128 max0;
        uint128 max1;
        uint16 reinvestBps;
        bool outerRebalance;
    }
    struct Order {
        address position;
        bool claim;
        bool gas0;
        uint160 low;
        uint160 high;
        uint64 deadline;
        uint256 revision;
        uint32 units;
        uint96 maxGasPrice;
        uint128 maxInput;
        uint128 minPayout;
        uint24 routeFee;
        int24 routeSpacing;
        uint256 usdRate;
        uint256 reinvestUsdRate;
        uint256 minClaimOut;
        bytes tariffRoute;
    }
    address public immutable feeSettlement;
    address public immutable factory;
    address public immutable treasury;
    IPoolManager public immutable manager;
    mapping(address=>Policy) public policies;
    mapping(address=>bool) private enrolled;
    event Configured(address indexed position,address indexed operator);
    event ClaimServiceFee(address indexed position,address indexed token,uint256 gross,uint256 fee);
    event ReinvestServiceFee(address indexed position,address indexed token,uint256 gross,uint256 fee);
    event Reinvested(address indexed position,uint256 amount0,uint256 amount1);
    event ReinvestRemainder(address indexed position,address indexed token,uint256 net,uint256 fee);
    event Executed(address indexed position,uint256 indexed revision,bool claim,uint256 nativePaid,address feeToken,uint256 feeUsed,address payoutToken,uint256 payout);
    error Unauthorized();
    error Limit();
    error Shortfall();
    error InvalidSwap();
    PyramidAuthority public immutable authority;
    constructor(IPoolManager m,address module,PyramidAuthority control,address feeTreasury){authority=control;if(module.code.length==0)revert Limit();feeSettlement=module;factory=control.factory();manager=m;if(block.chainid!=4663||feeTreasury.code.length==0)revert PyramidFees.UnsupportedChain();treasury=feeTreasury;}
    receive() external payable {if(msg.sender!=address(manager)&&msg.sender!=wrap(address(0))&&!enrolled[msg.sender])revert Unauthorized();}
    function enroll(address position) external {
        if(msg.sender!=factory)revert Unauthorized();
        enrolled[position]=true;
    }
    function autoRebalance(address position) external view returns(bool){return policies[position].innerRebalance||policies[position].outerRebalance;}
    function setRebuild(bool innerRebalance,bool outerRebalance) external {
        if(!enrolled[msg.sender])revert Unauthorized();
        policies[msg.sender].innerRebalance=innerRebalance;
        policies[msg.sender].outerRebalance=outerRebalance;
        emit Configured(msg.sender,policies[msg.sender].operator);
    }
    function configure(Policy calldata p) external {
        if(!enrolled[msg.sender]||p.operator!=address(authority)||p.mode>4||
            (p.mode==4?p.reinvestBps!=10000:p.reinvestBps>=10000)||(p.mode==0&&p.reinvestBps!=0)||
            (p.mode==0?p.thresholdUsd!=0:p.thresholdUsd<10 ether)||
            p.maxNative!=type(uint128).max||(p.max0==0&&p.max1==0))revert Limit();
        policies[msg.sender]=p;
        emit Configured(msg.sender,p.operator);
    }
    function fundedEdge(GridMath.Leg[] calldata legs,uint160 baseline,uint160 price) external pure returns(bool outer,bool due){
        int24 low=TickMath.MAX_TICK;
        int24 high=TickMath.MIN_TICK;
        for(uint256 i;i<legs.length;++i){
            GridMath.Leg calldata leg=legs[i];
            if(leg.liquidity==0)continue;
            if(leg.lower<low)low=leg.lower;
            if(leg.upper>high)high=leg.upper;
        }
        if(low>=high)return (true,false);
        uint160 lo=TickMath.getSqrtPriceAtTick(low);
        uint160 hi=TickMath.getSqrtPriceAtTick(high);
        if(price<lo||price>hi){

            if(price<lo){if(baseline>lo)baseline=lo;if(price>=baseline)return (true,false);}
            else {if(baseline<hi)baseline=hi;if(price<=baseline)return (true,false);}
            return (true,true);
        }
        return (false,false);
    }
    function claimBases(uint256 stop,uint256 take,uint256 keptX,uint256 keptY,uint256 x,uint256 y,uint160 p) external pure returns(uint256,uint256){
        uint256 kept=FullMath.mulDiv(keptX,p,1<<32)+FullMath.mulDiv(keptY,1<<160,p);
        uint256 all=kept+FullMath.mulDiv(x,p,1<<32)+FullMath.mulDiv(y,1<<160,p);
        if(kept==all)return(stop,take);
        return (FullMath.mulDivRoundingUp(stop,kept,all),FullMath.mulDivRoundingUp(take,kept,all));
    }

    using StateLibrary for IPoolManager;
    struct Source {uint8 version;address venue;PoolKey key;}
    function wrap(address asset) private pure returns(address){
        return asset==address(0)?address(bytes20(hex"0bd7d308f8e1639fab988df18a8011f41eacad73")):asset;
    }

    function referencePrice(PoolKey memory local,bytes calldata path) public view returns(uint160){
        Source[] memory markets=abi.decode(path,(Source[]));
        if(markets.length==0||markets.length>5)revert InvalidSwap();
        uint256 rate=1<<96;
        address current=wrap(Currency.unwrap(local.currency0));
        for(uint256 i;i<markets.length;i++){
            Source memory m=markets[i];
            uint256 price;
            address a;address b;
            if(m.version==4){
                PoolId id=PoolId.wrap(keccak256(abi.encode(m.key)));
                if(PoolId.unwrap(id)==keccak256(abi.encode(local))||manager.getLiquidity(id)==0)revert ReferenceChanged();
                (price,,,)=manager.getSlot0(id);
                a=wrap(Currency.unwrap(m.key.currency0));b=wrap(Currency.unwrap(m.key.currency1));
            }else{
                ISpotMarket pair=ISpotMarket(m.venue);
                a=pair.token0();b=pair.token1();
                if(m.version==2){
                    (uint256 x,uint256 y,)=pair.getReserves();
                    if(x==0||y==0)revert ReferenceChanged();
                    price=y/x<(1<<64)?Math.sqrt(FullMath.mulDiv(y,1<<192,x)):Math.sqrt((y<<128)/x)<<32;
                }else if(m.version==3&&pair.liquidity()!=0){
                    (price,,,,,,)=pair.slot0();
                }else revert ReferenceChanged();
            }
            if(price==0||a==b)revert ReferenceChanged();
            if(current==a){rate=FullMath.mulDiv(rate,price,1<<96); current=b;}
            else if(current==b){rate=FullMath.mulDiv(rate,1<<96,price); current=a;}
            else revert ReferenceChanged();
        }
        if(current!=wrap(Currency.unwrap(local.currency1))||rate<=TickMath.MIN_SQRT_PRICE||rate>=TickMath.MAX_SQRT_PRICE-1)revert ReferenceChanged();
        return uint160(rate);
    }
    event ReferenceCentered(address indexed position,uint160 local,uint160 main,uint160 center);
    error ReferenceChanged();

    function reachable(PoolId pool,uint160 here,int24 current,uint160 target,int24 spacing) private view returns(uint160){
        if(here==target||manager.getLiquidity(pool)!=0)return here;
        bool down=target<here;
        int24 end=TickMath.getTickAtSqrtPrice(target);
        current=current/spacing-(current%spacing<0?int24(1):int24(0));
        end=end/spacing-(end%spacing<0?int24(1):int24(0));
        int24 start=down?current:current+1;
        int16 last=int16(end>>8);
        for(int16 w=int16(start>>8);down?w>=last:w<=last;w+=down?int16(-1):int16(1)){
            uint256 bits=manager.getTickBitmap(pool,w);
            if(w==int16(start>>8)){
                uint8 b=uint8(uint24(start));
                bits&=down?type(uint256).max>>(255-b):type(uint256).max<<b;
            }
            if(bits==0)continue;
            int24 t=(int24(w)<<8)+int24(uint24(down?BitMath.mostSignificantBit(bits):BitMath.leastSignificantBit(bits)));
            uint160 boundary=TickMath.getSqrtPriceAtTick(t*spacing);
            return (down?boundary>target:boundary<target)?boundary:target;
        }
        return target;
    }

    int256 transient private externalObservation;
    int256 transient private localObservation;
    bool transient private localOnly;
    function align(PoolKey calldata k,uint160,uint160 previous,uint32,uint32,bool,
        int24 lowTick,int24 highTick,uint160 ref,bool) external returns(uint160 center){
        if(!enrolled[msg.sender]||block.chainid!=4663)revert Unauthorized();
        PoolId pool=PoolId.wrap(keccak256(abi.encode(k)));
        (uint160 here,int24 tick,,)=manager.getSlot0(pool);
        if(localOnly&&manager.getLiquidity(pool)==0)revert ReferenceChanged();
        bool local=localOnly||here!=ref&&reachable(pool,here,tick,ref,k.tickSpacing)!=ref;
        center=local?here:ref;
        int256 observation=local?localObservation:externalObservation;
        if(here==ref&&observation==0)observation=localObservation;
        if(center<TickMath.getSqrtPriceAtTick(lowTick)){
            if(center>=previous||observation>=0||int256(uint256(center))>=-observation||uint256(-observation)>=TickMath.getSqrtPriceAtTick(lowTick))revert ReferenceChanged();
        }else if(center>TickMath.getSqrtPriceAtTick(highTick)){
            if(center<=previous||observation<=0||int256(uint256(center))<=observation||uint256(observation)<=TickMath.getSqrtPriceAtTick(highTick))revert ReferenceChanged();
        }else revert ReferenceChanged();
        if(center!=here)this.moveEmpty(k,here,center);
        emit ReferenceCentered(msg.sender,here,ref,center);
    }
    function moveEmpty(PoolKey calldata k,uint160 here,uint160 center) external {
        if(msg.sender!=address(this))revert Unauthorized();
        BalanceDelta delta=manager.swap(k,SwapParams(center<here,-1,center),"");
        (uint160 actual,,,)=manager.getSlot0(PoolId.wrap(keccak256(abi.encode(k))));
        if(BalanceDelta.unwrap(delta)!=0||actual!=center)revert InvalidSwap();
    }
    PyramidBandGuard public immutable bandGuard = new PyramidBandGuard();

    function _work(IPyramidWork pos,Order calldata w,uint160 target,bytes memory route) private returns(PoolKey memory key){
        Policy storage policy=policies[w.position];
        if(w.claim||target!=0||policy.innerRebalance==policy.outerRebalance)
            return pos.work(w.claim,w.low,w.high,w.deadline,w.revision,target,route);

        bool outer=policy.outerRebalance;
        bytes memory state=bandGuard.capture(pos,outer);
        key=pos.work(false,w.low,w.high,w.deadline,w.revision,0,route);
        (uint160 actual,,,)=manager.getSlot0(PoolId.wrap(keccak256(abi.encode(key))));
        bandGuard.verify(state,actual,outer);
    }

    function runReference(Order calldata w,uint160 target,bytes calldata path,bytes calldata sig) external nonReentrant returns(uint256,uint256){
        uint256 startGas=gasleft();
        uint64 generation=authority.check(msg.sender);
        if(target==0||w.claim)revert Limit();

        if(!enrolled[w.position]||!policies[w.position].outerRebalance||policies[w.position].operator!=address(authority))revert Unauthorized();
        localOnly=path.length==128;
        if(!localOnly&&(path.length<416||(path.length-192)%224!=0))revert ReferenceChanged();
        uint160 low;uint160 high;
        (externalObservation,localObservation,low,high)=abi.decode(path[path.length-128:],(int256,int256,uint160,uint160));
        PoolKey memory market=IPyramidWork(w.position).marketKey();
        uint160 live;
        if(localOnly){
            if(externalObservation!=0||localObservation==0)revert ReferenceChanged();
            (live,,,)=manager.getSlot0(PoolId.wrap(keccak256(abi.encode(market))));
        }else live=referencePrice(market,path);
        if(low==0||target<low||target>high||live<low||live>high)revert ReferenceChanged();
        return _run(w,sig,target,live,startGas,generation);
    }
    function run(Order calldata w,bytes calldata sig) external nonReentrant returns(uint256,uint256){
        uint256 startGas=gasleft();
        return _run(w,sig,0,0,startGas,authority.check(msg.sender));
    }
    function _run(Order calldata w,bytes calldata sig,uint160 targetPrice,uint160 live,uint256 startGas,uint64 generation) private returns(uint256 used,uint256 payout){
        if(targetPrice!=0&&!localOnly)PyramidReviewer(authority.reviewer()).externalMarket(w.position,live,targetPrice);
        Policy memory policy=policies[w.position];
        IPyramidWork pos=IPyramidWork(w.position);
        if(!enrolled[w.position]||policy.operator!=address(authority)||w.deadline>block.timestamp+120||
          sig.length!=0||pos.reviewer()!=authority.reviewer())revert Unauthorized();
        if(w.claim?(policy.mode==0||w.usdRate==0||w.minPayout<policy.thresholdUsd):(!(policy.innerRebalance||policy.outerRebalance)||w.minPayout!=0||w.usdRate!=0))revert Limit();
        uint256 cost=uint256(w.units)*tx.gasprice;
        if(cost==0||tx.gasprice>w.maxGasPrice||w.maxInput==0||
            w.maxInput>(w.gas0?policy.max0:policy.max1))revert Limit();
        bytes4 marker=bytes4(keccak256("PyramidRebuildGas"));
        bool fallbackGas=!w.claim&&bytes4(w.tariffRoute)==marker;
        bytes memory workRoute=w.tariffRoute;
        if(fallbackGas){
            if(cost>policy.maxNative)revert Limit();
            workRoute=abi.encodePacked(marker,abi.encode(w.gas0,w.routeFee,w.routeSpacing,cost,w.maxInput,w.tariffRoute[4:],w.gas0?policy.max1:policy.max0));
        }
        PoolKey memory key=_work(pos,w,live,workRoute);
        Currency token=w.gas0?key.currency0:key.currency1;
        if(fallbackGas)used=pos.rebuildGasInput();
        else if(token.isAddressZero()){
            if(cost>w.maxInput)revert Limit();
            pos.takeFee(w.gas0,cost);
            used=cost;
        }else if(w.claim&&w.routeSpacing==0&&w.routeFee==0){
            used=abi.decode(_settleFees(abi.encodeCall(PyramidFeeSettlement.buyGas,
                (manager,IFeePosition(address(pos)),token,w.gas0,cost,w.maxInput,w.tariffRoute))),(uint256));
        }else{
            PoolKey memory route;
            route.currency1=token;
            route.fee=w.routeFee;
            route.tickSpacing=w.routeSpacing;
            if(route.fee>=1000000||route.tickSpacing<=0)revert Limit();
            (used,)=_swap(route,false,int256(cost),w.maxInput,pos,w.gas0);
        }
        if(!fallbackGas)PyramidReviewer(authority.reviewer()).gasConversion(w.position,Currency.unwrap(token),used,cost);
        Currency target;
        if(w.claim){
            IExecutorRevenue(treasury).mark(w.position);
            (target,payout)=_fees(pos,key,policy,w);
            IExecutorRevenue(treasury).mark(w.position);
        }
        cost=authority.reimburse{value:cost}(w.position,msg.sender,generation,startGas-gasleft());
        emit Executed(w.position,w.revision,w.claim,cost,Currency.unwrap(token),used,Currency.unwrap(target),payout);
    }

    function openReferred(address parent,bytes calldata opening) external payable returns(address) {
        if(address(this)!=factory||(bytes4(opening)!=0x940f6351&&bytes4(opening)!=0xf8c00f63))revert Unauthorized();
        IExecutorRevenue(treasury).refer(msg.sender,parent);
        (bool ok,bytes memory out)=factory.delegatecall(opening);
        if(!ok)assembly ("memory-safe"){revert(add(out,32),mload(out))}
        return abi.decode(out,(address));
    }
    function _fees(IPyramidWork pos,PoolKey memory key,Policy memory p,Order calldata w) private returns(Currency,uint256){
        PyramidFeeSettlement.Terms memory terms=PyramidFeeSettlement.Terms(
            p.mode,p.reinvestBps,w.low,w.high,w.deadline,w.revision,w.usdRate,w.minPayout,w.minClaimOut);
        return abi.decode(_settleFees(abi.encodeCall(PyramidFeeSettlement.process,
            (manager,treasury,IFeePosition(address(pos)),key,terms,w.tariffRoute))),(Currency,uint256));
    }
    function _settleFees(bytes memory callData) private returns(bytes memory result){
        bool ok;(ok,result)=feeSettlement.delegatecall(callData);
        if(!ok)assembly ("memory-safe"){revert(add(result,32),mload(result))}
    }
    function _swap(PoolKey memory k,bool zeroForOne,int256 amount,uint256 cap,IPyramidWork pos,bool first)
        private returns(uint256,uint256){
        bytes memory r=manager.unlock(abi.encode(k,zeroForOne,amount,cap,pos,first));
        return abi.decode(r,(uint256,uint256));
    }
    function unlockCallback(bytes calldata data) external returns(bytes memory){
        if(msg.sender!=address(manager)||!_reentrancyGuardEntered())revert Unauthorized();
        if(bytes4(data)==bytes4(keccak256("PyramidFeeGasPath")))return _settleFees(abi.encodeCall(PyramidFeeSettlement.settleGas,(manager,data[4:])));
        (PoolKey memory k,bool zeroForOne,int256 amount,uint256 cap,IPyramidWork pos,bool first)=
            abi.decode(data,(PoolKey,bool,int256,uint256,IPyramidWork,bool));
        BalanceDelta d=manager.swap(k,SwapParams(zeroForOne,amount,zeroForOne?TickMath.MIN_SQRT_PRICE+1:TickMath.MAX_SQRT_PRICE-1),"");
        int256 input=zeroForOne?d.amount0():d.amount1();
        int256 output=zeroForOne?d.amount1():d.amount0();
        if(input>=0||output<=0||uint256(-input)>cap||(amount>0?output!=amount:input!=amount))revert InvalidSwap();
        Currency src=zeroForOne?k.currency0:k.currency1;
        Currency dst=zeroForOne?k.currency1:k.currency0;
        uint256 used=uint256(-input);
        if(address(pos)!=address(0))pos.takeFee(first,used);
        manager.sync(src);
        if(!src.isAddressZero())src.transfer(address(manager),used);
        if(manager.settle{value:src.isAddressZero()?used:0}()!=used)revert InvalidSwap();
        manager.take(dst,address(this),uint256(output));
        return abi.encode(used,uint256(output));
    }
}

contract PyramidBandGuard {
    struct Grid {
        GridMath planner;
        GridMath.Range range;
        GridMath.Leg[] legs;
        uint160 anchor;
        uint160 previous;
        uint160 price;
    }

    function capture(IPyramidWork pos,bool outer) external view returns(bytes memory){
        Grid memory g;
        (,g.range,g.legs,g.anchor,g.previous,g.price)=pos.snapshot();
        g.planner=pos.planner();
        _verify(g,g.price,outer);
        return abi.encode(g);
    }

    function verify(bytes calldata state,uint160 price,bool outer) external view {
        Grid memory g=abi.decode(state,(Grid));
        if(price!=g.price)_verify(g,price,outer);
    }

    function _verify(Grid memory g,uint160 price,bool outer) private view {
        (bool outside,)=PyramidExecutor(payable(msg.sender)).fundedEdge(g.legs,g.previous,price);

        if(!outside&&g.range.nearPct!=100)(outside,)=g.planner.trigger(g.range,g.anchor,g.previous,price);
        if(outside!=outer)revert PyramidExecutor.Unauthorized();
    }
}

interface IExecutorRevenue {function mark(address pos) external; function refer(address payer,address parent) external;}
