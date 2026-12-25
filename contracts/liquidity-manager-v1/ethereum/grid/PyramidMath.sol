pragma solidity 0.8.30;
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

contract PyramidMath {

    struct Range { int24 spacing; uint32 down; uint32 up; bool inverse; uint8 nearPct; uint32 lowerBps; uint32 upperBps; }
    struct Leg { int24 lower; int24 upper; uint128 liquidity; }

    function matchBands(Leg[] calldata oldBands,Leg[] calldata next) external pure
        returns(uint128[] memory retained,uint128[] memory burns){
        uint256[] memory slots=new uint256[](next.length*2+1);
        retained=new uint128[](next.length);
        burns=new uint128[](oldBands.length);
        for(uint256 i;i<next.length;++i){
            uint256 j=bandSlot(next[i],slots.length);
            while(slots[j]!=0)j=(j+1)%slots.length;
            slots[j]=i+1;
        }
        for(uint256 i;i<oldBands.length;++i){
            Leg calldata leg=oldBands[i]; uint128 keep;
            for(uint256 j=bandSlot(leg,slots.length);slots[j]!=0;j=(j+1)%slots.length){
                uint256 index=slots[j]-1;
                Leg calldata dest=next[index];
                if(dest.lower==leg.lower&&dest.upper==leg.upper){
                    uint128 available=dest.liquidity-retained[index];
                    keep=leg.liquidity<available?leg.liquidity:available;
                    retained[index]+=keep;
                    break;
                }
            }
            burns[i]=leg.liquidity-keep;
        }
    }
    function bandSlot(Leg calldata leg,uint256 length) private pure returns(uint256 slot){
        assembly ("memory-safe") {
            mstore(0,or(shl(24,and(calldataload(leg),0xffffff)),and(calldataload(add(leg,32)),0xffffff)))
            slot:=mod(keccak256(0,32),length)
        }
    }
    function principal(Leg[] calldata legs,uint160 p) external pure returns(uint256 a,uint256 b){
        for(uint256 i;i<legs.length;++i){
            Leg calldata leg=legs[i];
            uint160 lo=TickMath.getSqrtPriceAtTick(leg.lower);
            uint160 hi=TickMath.getSqrtPriceAtTick(leg.upper);
            uint160 x=p<lo?lo:p>hi?hi:p;
            a+=SqrtPriceMath.getAmount0Delta(x,hi,leg.liquidity,false);
            b+=SqrtPriceMath.getAmount1Delta(lo,x,leg.liquidity,false);
        }
    }
    struct Plan {
        Leg[] legs;
        uint256 used0;
        uint256 used1;
        int24 bottom;
        int24 top;
    }
    struct Grid { int24 bottom; int24 bid; int24 ask; int24 top; int24 step; }
    error InvalidRange();
    error InvalidBudget();

    function product(uint160 x,uint256 a) private pure returns(uint256 hi,uint256 lo){
        uint256 xa=uint256(x)*a;
        assembly ("memory-safe") {
            let mm := mulmod(x,xa,not(0))
            lo := mul(x,xa)
            hi := sub(sub(mm,lo),lt(mm,lo))
        }
    }
    function cmp(uint160 x,uint256 a,uint160 y,uint256 b) private pure returns(int8){
        (uint256 h,uint256 l)=product(x,a);
        (uint256 j,uint256 k)=product(y,b);
        if(h==j&&l==k)return 0;
        return h>j||(h==j&&l>k)?int8(1):int8(-1);
    }
    function check(Range memory r) private pure {

        unchecked{
        if(uint24(r.spacing-1)>=32767||r.down-1>=9999||r.up-1>=1000000||
            r.nearPct-1>=100||r.lowerBps-1>=9999||r.upperBps-1>=1000000||
            (r.nearPct<100&&(r.lowerBps<100||r.upperBps<100||r.lowerBps>=r.down||r.upperBps>=r.up)))revert InvalidRange();
        }
    }
    function trigger(Range memory r,uint160 anchor,uint160 last,uint160 price) external pure returns(bool reset,bool due){
        check(r);
        (uint160 a,uint160 p)=r.inverse?(price,anchor):(anchor,price);
        reset=cmp(p,10000,a,10000-r.down)<0||cmp(p,10000,a,10000+r.up)>0;
        (a,p)=r.inverse?(price,last):(last,price);
        due=(r.nearPct<100&&reset)||cmp(p,10000,a,10000-r.lowerBps)<=0||cmp(p,10000,a,10000+r.upperBps)>=0;
        if(r.nearPct==100)reset=due;
    }

    function bound(int24 s,uint160 anchor,uint256 left,uint256 right,bool lower) private pure returns(int24){
        uint256 scale=Math.sqrt((right<<160)/left)+1;
        uint256 upper=(uint256(anchor)*scale+type(uint80).max)>>80;
        int24 lo=TickMath.MIN_TICK/s*s;
        int24 hi=TickMath.MAX_TICK/s*s;
        if(upper<=TickMath.MIN_SQRT_PRICE)return lo;
        int24 t=upper>=TickMath.MAX_SQRT_PRICE?hi:TickMath.getTickAtSqrtPrice(uint160(upper));
        int24 u=t/s*s;
        if(u>t)u-=s;
        if(u<lo)return lo;
        int8 sign=cmp(TickMath.getSqrtPriceAtTick(u),left,anchor,right);
        if(lower&&sign<0&&u<hi)return u+s;
        if(!lower&&sign>0&&u>lo)return u-s;
        return u;
    }
    function grid(Range memory r,uint160 anchor,uint160 p) public pure returns(Grid memory g){
        check(r);
        if(anchor<TickMath.MIN_SQRT_PRICE||anchor>=TickMath.MAX_SQRT_PRICE)revert InvalidRange();
        int24 s=r.spacing;
        g.step=s;
        if(r.nearPct==100){
            if(p<TickMath.MIN_SQRT_PRICE||p>=TickMath.MAX_SQRT_PRICE)revert InvalidRange();

            g.bottom=r.inverse?bound(s,p-1,10000+r.up,10000,true):bound(s,p-1,10000,10000-r.down,true);
            g.top=r.inverse?bound(s,p+1,10000-r.down,10000,false):bound(s,p+1,10000,10000+r.up,false);
            if(g.bottom>=g.top)revert CoreBelowTickSpacing();
        }else{
        g.bottom=r.inverse?bound(s,anchor,10000+r.up,10000,true):bound(s,anchor,10000,10000-r.down,true);
        g.top=r.inverse?bound(s,anchor,10000-r.down,10000,false):bound(s,anchor,10000,10000+r.up,false);
        if(g.bottom>=g.top)revert InvalidRange();
        }
        locate(g,p);
    }
    function locate(Grid memory g,uint160 p) private pure {
        int24 s=g.step;
        int24 tick=TickMath.getTickAtSqrtPrice(p);
        int24 bid=tick/s*s;
        if(tick<bid)bid-=s;
        if(bid<g.bottom){g.bid=g.bottom;g.ask=g.bottom;}
        else if(bid>=g.top){g.bid=g.top;g.ask=g.top;}
        else {g.bid=bid;g.ask=p==TickMath.getSqrtPriceAtTick(bid)?bid:bid+s;}
    }

    function put(Plan memory plan,uint256 n,uint160 p,int24 low,int24 high,uint256 a,uint256 b)
        private pure returns(uint256){
        if(a==0&&b==0)return n;
        uint160 l=TickMath.getSqrtPriceAtTick(low);
        uint160 h=TickMath.getSqrtPriceAtTick(high);
        uint128 liq=LiquidityAmounts.getLiquidityForAmounts(p,l,h,a,b);
        if(liq==0)return n;
        uint160 x=p<l?l:p>h?h:p;
        uint256 cost0=cost(true,x,h,liq);
        uint256 cost1=cost(false,l,x,liq);
        if(cost0>a||cost1>b)revert InvalidBudget();
        plan.used0+=cost0;
        plan.used1+=cost1;
        return record(plan,n,low,high,liq);
    }

    uint128 private constant DEPTH = uint128(type(int128).max);
    function cost(bool sell,uint160 a,uint160 b,uint128 depth) private pure returns(uint256){
        return sell?SqrtPriceMath.getAmount0Delta(a,b,depth,true):SqrtPriceMath.getAmount1Delta(a,b,depth,true);
    }
    function affordable(bool sell,uint160 a,uint160 b,uint256 amount) private pure returns(uint256){
        unchecked{return amount*DEPTH/cost(sell,a,b,DEPTH);}
    }
    function record(Plan memory plan,uint256 n,int24 a,int24 b,uint256 depth) private pure returns(uint256){
        if(depth>DEPTH)revert InvalidBudget();
        if(a>b)(a,b)=(b,a);
        plan.legs[n]=Leg(a,b,uint128(depth));
        unchecked{return n+1;}
    }

    function tailStep(uint256 core) private pure returns(uint256){
        if(core<500)return 500;
        if(core<=1000)return 1000;
        return core;
    }

    uint256 private constant MAX_TAIL_BANDS = 16;
    uint256 private constant NEAR_TAIL_BANDS = 3;

    function interiorOffsets(uint256 outer,uint256 core) private pure returns(uint256[] memory offsets){
        uint256 step=tailStep(core);
        uint256 full=(outer-core+step-1)/step;
        uint256 count=full<MAX_TAIL_BANDS?full:MAX_TAIL_BANDS;
        offsets=new uint256[](count);
        for(uint256 i;i<count;++i){
            uint256 index=i;
            if(full>count&&i>NEAR_TAIL_BANDS)
                index=NEAR_TAIL_BANDS+(i-NEAR_TAIL_BANDS)*(full-NEAR_TAIL_BANDS)/(count-NEAR_TAIL_BANDS);
            offsets[i]=core+index*step;
        }
    }

    function centre(Plan memory plan,Grid memory g,uint160 p,int24 hi,int24 lo,uint256 a,uint256 b,uint256 merge)
        private pure returns(uint256 n,uint256 bridge){
        unchecked{
        int24 ask=g.ask;int24 bid=g.bid;
        if(ask==bid||a==0||b==0)return(0,0);
        uint160 high=TickMath.getSqrtPriceAtTick(hi);
        uint160 low=TickMath.getSqrtPriceAtTick(lo);
        uint160 above=TickMath.getSqrtPriceAtTick(ask);
        uint160 below=TickMath.getSqrtPriceAtTick(bid);
        uint256 need0=affordable(true,p,high,a);
        uint256 need1=affordable(false,low,p,b);
        uint256 allowed0=affordable(true,p,above,hi>ask&&a>1?a-1:a);
        uint256 allowed1=affordable(false,below,p,lo<bid&&b>1?b-1:b);
        uint256 target=Math.max(need0,need1);
        bridge=Math.min(target+1,Math.min(allowed0,allowed1));

        if(merge!=0||bridge<target){
            bool sell=merge==1&&need0<=allowed1?true:merge==2&&need1<=allowed0?false:need0<=need1;
            bridge=sell?need0:need1;
            if(bridge==0){
                bridge=Math.min(affordable(true,p,above,a),affordable(false,below,p,b));
                if(bridge==0)return(0,0);
            }else if(sell){ask=hi;above=high;g.ask=hi;}
            else{bid=lo;below=low;g.bid=lo;}
        }
        n=record(plan,0,bid,ask,bridge);
        plan.used0=cost(true,p,above,uint128(bridge));
        plan.used1=cost(false,below,p,uint128(bridge));
        }
    }

    function side(Plan memory plan,uint256 n,bool sell,int24 start,int24[] memory edges,uint256 amount,uint256 core,uint256 bridge)
        private pure returns(uint256){
        if(edges.length==0||amount==0)return n;
        uint256 nearDepth=bridge;
        if(start!=edges[0]){
            uint160 first=TickMath.getSqrtPriceAtTick(start);
            uint160 last=TickMath.getSqrtPriceAtTick(edges[0]);
            uint256 rem=core-(sell?plan.used0:plan.used1);
            nearDepth=affordable(sell,first,last,rem);
            if(bridge!=0&&nearDepth==bridge)nearDepth=bridge-1;
            if(nearDepth!=0){
                n=record(plan,n,start,edges[0],nearDepth);
                uint256 paid=cost(sell,first,last,uint128(nearDepth));
                if(sell)plan.used0+=paid;else plan.used1+=paid;
            }else nearDepth=bridge;
        }
        return tail(plan,n,sell,edges,amount-core,nearDepth);
    }

    function tail(Plan memory plan,uint256 n,bool sell,int24[] memory e,uint256 budget,uint256 peak)
        private pure returns(uint256){
        unchecked{
        uint256 count=e.length-1;
        if(count==0||budget==0)return n;
        uint160[] memory prices=new uint160[](e.length);
        uint256 total;uint256 weighted;
        prices[0]=TickMath.getSqrtPriceAtTick(e[0]);
        for(uint256 i;i<count;++i){
            prices[i+1]=TickMath.getSqrtPriceAtTick(e[i+1]);
            uint256 width=cost(sell,prices[i],prices[i+1],DEPTH);
            total+=width;weighted+=i*width;
        }

        uint256 scaled=budget*DEPTH;
        uint256 mean=scaled/total;
        uint256 slope=Math.max(1,scaled/(count*total-weighted));
        if(peak>mean&&count>1)slope=Math.min(slope,Math.max(1,(peak-1-mean)/(count-1)));
        uint256 head=mean+Math.mulDiv(slope,weighted,total);
        if((peak>mean&&head>=peak)||(head==peak&&head!=0))head=peak-1;
        uint256 left=budget;
        for(uint256 i;i<count&&head>i*slope&&left!=0;++i){
            uint256 depth=head-i*slope;
            if(depth>DEPTH)revert InvalidBudget();
            uint256 paid=cost(sell,prices[i],prices[i+1],uint128(depth));
            if(paid>left){
                depth=affordable(sell,prices[i],prices[i+1],left);
                if(depth==0)break;
                paid=cost(sell,prices[i],prices[i+1],uint128(depth));

                head=depth+i*slope;
            }
            n=record(plan,n,e[i],e[i+1],depth);
            left-=paid;
        }
        if(sell)plan.used0+=budget-left;else plan.used1+=budget-left;
        return n;
        }
    }

    function anchorCuts(Range memory r,int24 spacing,uint160 anchor) private pure returns(int24[] memory cuts){
        uint256[] memory lower=interiorOffsets(r.down,r.lowerBps);
        uint256[] memory upper=interiorOffsets(r.up,r.upperBps);
        cuts=new int24[](lower.length+upper.length+1);
        for(uint256 i;i<cuts.length;++i){
            bool down=i<lower.length;
            uint256 factor=10000;
            if(down)factor-=lower[lower.length-1-i];
            if(i>lower.length)factor+=upper[i-lower.length-1];
            cuts[i]=r.inverse?bound(spacing,anchor,factor,10000,i>lower.length):bound(spacing,anchor,10000,factor,down);
        }
    }
    function wings(Range memory r,Grid memory g,int24[] memory cuts,uint160 p,bool sell)
        private pure returns(int24[] memory e){
        int24 last=sell?g.top:g.bottom;
        int24 start=sell?g.ask:g.bid;
        if(start==last)return new int24[](0);
        uint256 factor=(sell!=r.inverse)?10000+r.upperBps:10000-r.lowerBps;
        int24 near=r.inverse?bound(g.step,p,factor,10000,!sell):bound(g.step,p,10000,factor,!sell);
        if(sell?near<=start:near>=start)near=sell?start+g.step:start-g.step;
        if(sell?near>=last:near<=last){e=new int24[](1);e[0]=last;return e;}
        e=new int24[](cuts.length+2);
        e[0]=near;
        uint256 n=1;
        bool ascending=sell!=r.inverse;
        for(uint256 i;i<cuts.length;++i){
            int24 t=cuts[ascending?i:cuts.length-1-i];
            if(sell?t>e[n-1]&&t<last:t<e[n-1]&&t>last)e[n++]=t;
        }
        e[n++]=last;
        assembly ("memory-safe") {mstore(e,n)}
    }
    error CoreBelowTickSpacing();

    function corePlan(Grid memory g,uint160 p,uint256 a,uint256 b) private pure returns(Plan memory plan){
        plan.bottom=g.bottom;
        plan.top=g.top;
        Leg[] memory legs=new Leg[](2);
        plan.legs=legs;
        uint256 n;
        int24 split=g.bid;
        if(g.bid!=g.ask && a!=0 && b!=0){
            uint160 lo=TickMath.getSqrtPriceAtTick(g.bottom);
            uint160 hi=TickMath.getSqrtPriceAtTick(g.top);

            if(g.bid==g.bottom)split=g.ask;
            else if(g.ask<g.top){
                uint256 l0=Math.mulDiv(a,Math.mulDiv(p,hi,1<<96),hi-p);
                uint256 l1=Math.mulDiv(b,1<<96,p-lo);
                if(l0>=l1)split=g.ask;
            }
        }else if(b==0)split=g.ask;
        if(split==g.ask){
            if(g.bottom<split&&b!=0)n=put(plan,n,p,g.bottom,split,a,b);
            if(split<g.top)n=put(plan,n,p,split,g.top,a-plan.used0,0);
        }else{
            if(split<g.top&&a!=0)n=put(plan,n,p,split,g.top,a,b);
            if(g.bottom<split)n=put(plan,n,p,g.bottom,split,0,b-plan.used1);
        }
        assembly ("memory-safe") {mstore(legs,n)}
    }
    function complement(Range calldata r,uint160 center,uint160 p,Leg calldata old,uint256 a,uint256 b) public pure returns(Leg memory leg){
        Grid memory g=grid(r,center,center);
        int24 low;int24 high;
        int24 tick=TickMath.getTickAtSqrtPrice(p);
        int24 floor=tick/r.spacing*r.spacing;
        if(floor>tick)floor-=r.spacing;
        if(a!=0&&old.upper<g.top){
            int24 ceil=floor;
            if(floor<TickMath.MIN_TICK||TickMath.getSqrtPriceAtTick(floor)<p)ceil+=r.spacing;
            low=old.upper>ceil?old.upper:ceil;high=g.top;
        }else if(b!=0&&old.lower>g.bottom){
            low=g.bottom;high=old.lower<floor?old.lower:floor;
        }
        if(low>=high)return leg;
        leg=Leg(low,high,LiquidityAmounts.getLiquidityForAmounts(p,TickMath.getSqrtPriceAtTick(low),TickMath.getSqrtPriceAtTick(high),a,b));
    }

    function extraWing(Range calldata r,uint160 anchor,uint160 center,uint160 p,Leg[] calldata existing,uint256 a,uint256 b)
        external pure returns(Leg[] memory){
        if(r.nearPct==100){
            Leg[] memory wing=new Leg[](existing.length==1?1:0);
            if(wing.length!=0)wing[0]=complement(r,center,p,existing[0],a,b);
            return wing;
        }
        bool above=a!=0;
        bool below=b!=0;
        for(uint256 i;i<existing.length&&(above||below);++i){
            if(above&&TickMath.getSqrtPriceAtTick(existing[i].upper)>center)above=false;
            if(below&&TickMath.getSqrtPriceAtTick(existing[i].lower)<center)below=false;
        }
        if(!above&&!below)return new Leg[](0);

        Leg[] memory wing=_build(r,anchor,center,center,above?a:0,below?b:0).legs;
        uint256 count;
        for(uint256 i;i<wing.length;++i){
            Leg memory leg=wing[i];
            if(above?TickMath.getSqrtPriceAtTick(leg.lower)>=p:TickMath.getSqrtPriceAtTick(leg.upper)<=p)wing[count++]=leg;
        }
        assembly ("memory-safe"){mstore(wing,count)}
        return wing;
    }

    function fundingPlan(Range memory r,uint160 anchor,uint160 center,uint160 p,uint256 a,uint256 b)
        external pure returns(Plan memory){
        return _build(r,anchor,center,p,a,b);
    }
    function buildFixed(Range memory r,uint160 anchor,uint160 p,uint256 a,uint256 b,uint256 count)
        external pure returns(Plan memory plan){
        if(count==0)revert InvalidBudget();
        return _build(r,anchor,p,p,a,b);
    }

    function reserveCuts(int24[] memory e,uint256 other,int24 s) private pure returns(int24[] memory out){
        if(e.length<2||e.length>=4||other>=4)return e;
        uint256 need=other==0?4:5-other;
        if(e.length>=need)return e;
        unchecked{
            int256 slots=(int256(e[e.length-1])-e[0])/s;
            uint256 count=Math.min(uint256(slots<0?-slots:slots),need-1);
            if(count+1==e.length)return e;
            out=new int24[](count+1);
            for(uint256 j;j<=count;++j)out[j]=e[0]+int24(slots*int256(j)/int256(count))*s;
        }
    }
    function build(Range memory r,uint160 anchor,uint160 p,uint256 a,uint256 b) external pure returns(Plan memory plan){
        return _build(r,anchor,p,p,a,b);
    }
    function _build(Range memory r,uint160 anchor,uint160 center,uint160 p,uint256 a,uint256 b) private pure returns(Plan memory plan){
        if(a>uint128(type(int128).max)||b>uint128(type(int128).max))revert InvalidBudget();
        Grid memory g=grid(r,anchor,center);

        if(center!=p){
            int24 fixedBid=g.bid;
            int24 fixedAsk=g.ask;
            locate(g,p);
            if(r.nearPct!=100&&a!=0&&b!=0&&g.bid!=g.ask){
                if(fixedBid<g.bid)g.bid=fixedBid;
                if(fixedAsk>g.ask)g.ask=fixedAsk;
            }
        }
        plan.bottom=g.bottom;
        plan.top=g.top;
        if(r.nearPct==100)return corePlan(g,p,a,b);
        int24[] memory cuts=anchorCuts(r,g.step,anchor);
        int24[] memory above=a==0?new int24[](0):wings(r,g,cuts,center,true);
        int24[] memory below=b==0?new int24[](0):wings(r,g,cuts,center,false);
        above=reserveCuts(above,below.length,g.step);
        below=reserveCuts(below,above.length,g.step);
        Leg[] memory legs=new Leg[](above.length+below.length+1);
        plan.legs=legs;
        uint256 n;

        uint256 core0=above.length<=1?a:a*r.nearPct/100;
        uint256 core1=below.length<=1?b:b*r.nearPct/100;
        int24 low=below.length==0?g.bid:below[0];
        int24 high=above.length==0?g.ask:above[0];
        uint256 merge;
        while(true){
            uint256 bridge;
            (n,bridge)=centre(plan,g,p,high,low,core0,core1,merge);
            uint256 mid=side(plan,n,true,g.ask,above,a,core0,bridge);
            n=side(plan,mid,false,g.bid,below,b,core1,bridge);
            if(bridge==0||merge!=0||g.ask==high||g.bid==low)break;
            if(mid>=3&&legs[2].liquidity>=legs[1].liquidity)merge=1;
            if(n>=mid+2&&legs[mid+1].liquidity>=legs[mid].liquidity)merge+=2;
            if(merge==0)break;
            plan.used0=0;plan.used1=0;
        }
        assembly ("memory-safe") { mstore(legs,n) }
    }
}
