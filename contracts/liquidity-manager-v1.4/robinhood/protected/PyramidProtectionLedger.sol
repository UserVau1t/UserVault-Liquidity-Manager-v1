pragma solidity 0.8.30;
import {PyramidFeeSettlement} from "../PyramidFeeSettlement.sol";
import {PyramidMath} from "../elysium-v9/PyramidMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PyramidExitState} from "./PyramidExitState.sol";
import {PyramidTariffState} from "../PyramidTariffState.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PyramidReviewer,PyramidAuthority} from "../PyramidAuthority.sol";
interface IMarkPosition {
    function authority() external view returns(PyramidAuthority);
    function manager() external view returns(IPoolManager);
    function revision() external view returns(uint256);
    function reviewer() external view returns(address);
    function exitRules() external view returns(PyramidExitState.Protection memory);
    function executor() external view returns(address);
    function marketKey() external view returns(PoolKey memory);
}
interface IMarkExecutor {function referencePrice(PoolKey memory key,bytes calldata path) external view returns(uint160);}
interface IProtectionLedgerProvider { function protectionLedger() external view returns(PyramidProtectionLedger); }
interface IArbProtectionClock {
    function arbBlockNumber() external view returns(uint256);
    function arbBlockHash(uint256 height) external view returns(bytes32);
}

contract PyramidProtectionLedger {
    PyramidFeeSettlement public immutable feeSettlement = new PyramidFeeSettlement();
    struct BandCost {uint160 low; uint160 high; uint256 x; uint256 y;}

    function fixedAdditions(PyramidMath.Leg[] calldata bands,uint160 price,uint256 x,uint256 y) public pure returns(uint128[] memory extra){
        extra=new uint128[](bands.length);
        BandCost[] memory costs=new BandCost[](bands.length);
        uint256 totalX; uint256 totalY; uint256 singleX; uint256 singleY;
        for(uint256 i;i<bands.length;++i){
            uint160 low=TickMath.getSqrtPriceAtTick(bands[i].lower);
            uint160 high=TickMath.getSqrtPriceAtTick(bands[i].upper);
            uint160 at=price<low?low:price>high?high:price;
            uint256 a=SqrtPriceMath.getAmount0Delta(at,high,bands[i].liquidity,true);
            uint256 b=SqrtPriceMath.getAmount1Delta(low,at,bands[i].liquidity,true);
            totalX+=a; totalY+=b;
            if(b==0)singleX+=a;
            if(a==0)singleY+=b;
            costs[i]=BandCost(low,high,a,b);
        }
        uint256 leftX=x; uint256 leftY=y;
        for(uint256 i;i<costs.length;++i){
            BandCost memory c=costs[i];
            if(c.x==0||c.y==0||x==0||y==0)continue;
            uint128 qty=LiquidityAmounts.getLiquidityForAmounts(price,c.low,c.high,
                FullMath.mulDiv(x,c.x,totalX),FullMath.mulDiv(y,c.y,totalY));
            extra[i]=qty;
            leftX-=SqrtPriceMath.getAmount0Delta(price,c.high,qty,true);
            leftY-=SqrtPriceMath.getAmount1Delta(c.low,price,qty,true);
        }
        for(uint256 i;i<costs.length;++i){
            BandCost memory c=costs[i];
            if(c.y==0&&c.x!=0&&leftX!=0)
                extra[i]=LiquidityAmounts.getLiquidityForAmount0(c.low,c.high,FullMath.mulDiv(leftX,c.x,singleX));
            else if(c.x==0&&c.y!=0&&leftY!=0)
                extra[i]=LiquidityAmounts.getLiquidityForAmount1(c.low,c.high,FullMath.mulDiv(leftY,c.y,singleY));
        }
    }

    function fixedTopUp(PyramidMath.Leg[] calldata bands,uint160 price,uint160 center,
                        uint256 x,uint256 y) external pure returns(uint128[] memory extra){
        extra=fixedAdditions(bands,price,x,y);
        if(center==0||bands.length<2)return extra;

        uint256[] memory order=new uint256[](bands.length);
        for(uint256 i;i<bands.length;++i){
            uint256 j=i;
            while(j!=0&&bands[order[j-1]].lower>bands[i].lower){order[j]=order[j-1];--j;}
            order[j]=i;
        }

        for(uint256 i=1;i<order.length;++i){
            if(bands[order[i-1]].upper>bands[order[i]].lower)return new uint128[](bands.length);
        }
        int24 pivot=TickMath.getTickAtSqrtPrice(center);
        guardWing(bands,order,extra,pivot,true);
        guardWing(bands,order,extra,TickMath.getSqrtPriceAtTick(pivot)==center?pivot-1:pivot,false);
    }
    function guardWing(PyramidMath.Leg[] calldata bands,uint256[] memory order,uint128[] memory extra,
                       int24 tick,bool above) private pure {
        uint256 seen;uint256 previousOld;uint256 previousNew;
        for(uint256 j;j<order.length;++j){
            uint256 i=order[above?j:order.length-1-j];
            PyramidMath.Leg calldata band=bands[i];
            if(above?band.upper<=tick:band.lower>tick)continue;
            uint256 old=band.liquidity;
            if(seen!=0 && !(seen==1&&old>previousOld)){

                uint256 limit=previousNew>old?previousNew-old-1:0;
                if(extra[i]>limit)extra[i]=uint128(limit);
            }
            previousOld=old;previousNew=old+extra[i];++seen;
        }
    }
    struct Flow { uint64 height; bytes32 parent; uint256 xBefore; uint256 yBefore; uint256 xAfter; uint256 yAfter; }
    struct Cursor {uint64 count; uint64 stopStart; uint64 takeStart;}
    mapping(address=>Cursor) public cursors;
    mapping(address=>mapping(uint64=>Flow)) private flows;
    struct Source { address root; bytes path; }
    struct Policy { Source[2] sources; bytes reserved; }
    struct FlowMark { bytes32 policy; uint256 x; uint256 y; }
    mapping(address=>bytes32) public currentPolicy;
    mapping(bytes32=>bytes) public policies;
    mapping(address=>mapping(uint64=>FlowMark)) public flowMarks;
    bytes4 private constant OPEN_POLICY=bytes4(keccak256("PyramidOpeningValuation"));
    error BadMark();
    function _height() private view returns(uint256 height,bool arb){
        (bool ok,bytes memory data)=address(100).staticcall{gas:5000}(abi.encodeCall(IArbProtectionClock.arbBlockNumber,()));
        if(ok&&data.length==32)return(abi.decode(data,(uint256)),true);
        return(block.number,false);
    }
    function _hash(uint256 height,bool arb) private view returns(bytes32){
        return arb?IArbProtectionClock(address(100)).arbBlockHash(height):blockhash(height);
    }

    bytes4 private constant ACTIVATE=bytes4(keccak256("PyramidActivateValuation"));

    function openingEvidence(bytes calldata envelope) external pure returns(bytes memory evidence){
        if(bytes4(envelope)!=OPEN_POLICY)revert BadMark();
        (,evidence)=abi.decode(envelope[4:],(bytes,bytes));
    }

    function acceptFundingRoute(bytes calldata envelope) external returns(bytes memory tariff){
        if(bytes4(envelope)!=OPEN_POLICY)revert BadMark();
        bytes memory policy;(tariff,policy)=abi.decode(envelope[4:],(bytes,bytes));
        _storePolicy(msg.sender,policy);
    }
    function _storePolicy(address pos,bytes memory policy) private returns(Policy memory p){
        if(bytes4(policy)==ACTIVATE){
            bytes memory body=new bytes(policy.length-4);
            assembly ("memory-safe"){mcopy(add(body,32),add(policy,36),mload(body))}
            (policy,)=abi.decode(body,(bytes,bytes));
        }
        p=abi.decode(policy,(Policy));
        PoolKey memory k=IMarkPosition(pos).marketKey();
        for(uint256 i;i<2;++i){
            address token=Currency.unwrap(i==0?k.currency0:k.currency1);
            Source memory src=p.sources[i];
            if(src.root!=address(0)&&src.root!=_stable())revert BadMark();
            if(src.path.length==0 && token!=src.root && !(token==_wrapped()&&src.root==address(0)))revert BadMark();
        }
        bytes32 id=keccak256(policy);
        if(policies[id].length==0)policies[id]=policy;
        currentPolicy[pos]=id;
    }

    function begin(bool stop,bool take,bytes calldata envelope) external returns(uint256 mark){
        if(bytes4(envelope)!=ACTIVATE)revert BadMark();
        (bytes memory data,)=abi.decode(envelope[4:],(bytes,bytes));
        _storePolicy(msg.sender,data);
        (uint256 a,uint256 b)=liveRates(msg.sender);
        mark=(uint256(_pack(a))<<128)|_pack(b);
        Cursor storage c=cursors[msg.sender];
        if(stop){c.stopStart=c.count;delete adjustedStop[msg.sender];}
        if(take){c.takeStart=c.count;delete adjustedTake[msg.sender];}
    }
    mapping(address=>uint256) public adjustedStop;
    mapping(address=>uint256) public adjustedTake;
    function liveRates(address p) public view returns(uint256,uint256){
        IMarkPosition pos=IMarkPosition(p);
        PoolKey memory k=pos.marketKey();
        uint256[2] memory v=PyramidReviewer(pos.reviewer()).rates(p,Currency.unwrap(k.currency0),Currency.unwrap(k.currency1));
        return (v[0],v[1]);
    }
    function riskState(address p) external view returns(uint256 a,uint256 b,uint256 stopBase,uint256 takeBase) {
        (a,b)=liveRates(p);
        PyramidExitState.Protection memory cfg=IMarkPosition(p).exitRules();
        stopBase=adjustedStop[p]==0?cfg.stopBase:adjustedStop[p];
        takeBase=adjustedTake[p]==0?cfg.takeBase:adjustedTake[p];
        if((cfg.stopBase!=0&&stopBase==type(uint256).max)||(cfg.takeBase!=0&&takeBase==type(uint256).max))revert BadMark();
    }
    function nextBase(uint256 v,uint256 oldNav,uint256 newNav) private pure returns(uint256){
        if(v==0||oldNav==0||newNav==0||v==type(uint256).max)return type(uint256).max;
        return FullMath.mulDivRoundingUp(v,newNav,oldNav);
    }
    function record(uint256 xb,uint256 yb,uint256 xa,uint256 ya) external {
        (uint256 height,bool arb)=_height();
        Cursor storage c=cursors[msg.sender];
        bytes32 id=currentPolicy[msg.sender];
        if(id!=0){
            FlowMark storage fm=flowMarks[msg.sender][c.count];
            fm.policy=id;

            if(xb==xa&&yb==ya){fm.x=1;fm.y=1;}
            else {
                try this.liveRates(msg.sender) returns(uint256 x,uint256 y){fm.x=x;fm.y=y;}catch{}
                uint256 oldNav=FullMath.mulDiv(xb,fm.x,1 ether)+FullMath.mulDiv(yb,fm.y,1 ether);
                uint256 newNav=FullMath.mulDiv(xa,fm.x,1 ether)+FullMath.mulDiv(ya,fm.y,1 ether);
                PyramidExitState.Protection memory cfg=IMarkPosition(msg.sender).exitRules();
                if(cfg.stopBase!=0)adjustedStop[msg.sender]=nextBase(adjustedStop[msg.sender]==0?cfg.stopBase:adjustedStop[msg.sender],oldNav,newNav);
                if(cfg.takeBase!=0)adjustedTake[msg.sender]=nextBase(adjustedTake[msg.sender]==0?cfg.takeBase:adjustedTake[msg.sender],oldNav,newNav);
            }
        }
        flows[msg.sender][c.count++]=Flow(uint64(height),_hash(height-1,arb),xb,yb,xa,ya);
    }
    function history(address position,uint64 index,uint64 limit) external view returns(Flow[] memory out){
        uint64 count=cursors[position].count;
        if(limit>32||index>count)revert BadMark();
        if(limit>count-index)limit=count-index;
        out=new Flow[](limit);
        for(uint64 i;i<limit;++i)out[i]=flows[position][index+i];
    }
    function _stable() private view returns(address){
        return block.chainid==4663?0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168:address(bytes20(hex"b47c4c8f73f009cc0c0d3f92b388d13e293f0b65"));
    }
    function _wrapped() private view returns(address){
        return block.chainid==4663?address(bytes20(hex"0bd7d308f8e1639fab988df18a8011f41eacad73")):address(bytes20(hex"ba876237b0f021a6c6d852d6c26e107997cc5e81"));
    }
    function _quote(address executor,address token,Source memory src,uint256 root) private view returns(uint256){
        if(root==0)revert BadMark();
        if(src.path.length==0){
            if(token!=src.root&&!(token==_wrapped()&&src.root==address(0)))revert BadMark();
            return root;
        }
        PoolKey memory lookup;
        lookup.currency0=Currency.wrap(token);lookup.currency1=Currency.wrap(src.root);
        uint256 sqrt=IMarkExecutor(executor).referencePrice(lookup,src.path);
        uint256 price=sqrt<=type(uint128).max?FullMath.mulDiv(root,sqrt*sqrt,1<<192):
            FullMath.mulDiv(root,FullMath.mulDiv(sqrt,sqrt,1<<64),1<<128);
        if(price==0)revert BadMark();
        return price;
    }
    function assetRate(address pos,address token) external view returns(uint256) {
        IMarkPosition p=IMarkPosition(pos);
        bytes32 id=currentPolicy[pos];
        if(id==bytes32(0))revert BadMark();
        Policy memory policy=abi.decode(policies[id],(Policy));
        PoolKey memory k=p.marketKey();
        uint256 i=token==Currency.unwrap(k.currency0)?0:1;
        if(i==1&&token!=Currency.unwrap(k.currency1))revert BadMark();
        Source memory src=policy.sources[i];
        bytes[2] memory alt;
        if(policy.reserved.length!=0)alt=abi.decode(policy.reserved,(bytes[2]));
        uint256 root=PyramidReviewer(p.reviewer()).rootRate(src.root);
        return _quoteWithBackup(p.executor(),token,src,root,alt[i]);
    }
    function _quoteWithBackup(address executor,address token,Source memory src,uint256 root,bytes memory backup) private view returns(uint256){
        if(backup.length==0)return _quote(executor,token,src,root);
        try this.sourceRate(executor,token,src,root) returns(uint256 value){return value;}
        catch{return _quote(executor,token,Source(src.root,backup),root);}
    }
    function sourceRate(address executor,address token,Source calldata src,uint256 root) external view returns(uint256){
        return _quote(executor,token,src,root);
    }
    function _pack(uint256 value) private pure returns(uint128){
        uint256 bits;uint256 v=value;
        while(v>type(uint120).max){v>>=1;++bits;}
        return uint128((bits<<120)|v);
    }

    function protectiveClose(PyramidExitState.ExitOrder calldata w,bytes calldata signature)
        external view returns(uint256 stopBase,uint256 takeBase,bytes memory settlement){
        IMarkPosition position=IMarkPosition(msg.sender);
        PyramidTariffState.Limits calldata lim=w.bounds;
        if(lim.revision!=position.revision()||block.timestamp>lim.deadline||lim.deadline>block.timestamp+120)revert PyramidTariffState.Stale();
        PoolKey memory k=position.marketKey();
        (uint160 p,,,)=StateLibrary.getSlot0(position.manager(),k.toId());
        if(lim.low==0||p<lim.low||p>lim.high)revert PyramidTariffState.Slippage();
        if(signature.length!=0)revert BadMark();
        PyramidExitState.Protection memory cfg=position.exitRules();
        PyramidExitState.ExitOrder memory live=w;
        (uint256 a,uint256 b)=liveRates(msg.sender);
        live.rootUsdRate=(uint256(_pack(a))<<128)|_pack(b);
        stopBase=adjustedStop[msg.sender];takeBase=adjustedTake[msg.sender];
        if(stopBase==0)stopBase=cfg.stopBase;
        if(takeBase==0)takeBase=cfg.takeBase;
        if((w.stop?stopBase:takeBase)==type(uint256).max)revert BadMark();
        settlement=abi.encode(PyramidTariffState.Action.Withdraw,PyramidTariffState.Pair(0,0),uint256(10000),p,lim,abi.encode(live));
    }
}
