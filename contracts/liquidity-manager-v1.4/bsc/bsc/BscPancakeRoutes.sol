pragma solidity 0.8.30;

import {BscConfig} from "../BscConfig.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20,SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IBscWrapped {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}
interface IPancakeV2 {
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256,uint256,address[] calldata,address,uint256) external;
    function getAmountsIn(uint256 amountOut,address[] calldata path) external view returns(uint256[] memory);
    function swapExactTokensForTokens(uint256,uint256,address[] calldata,address,uint256) external returns(uint256[] memory);
    function swapTokensForExactTokens(uint256,uint256,address[] calldata,address,uint256) external returns(uint256[] memory);
}
interface IPancakeV3 {
    struct Swap { bytes path; address recipient; uint256 deadline; uint256 amount; uint256 limit; }
    function exactInput(Swap calldata params) external payable returns(uint256);
    function exactOutput(Swap calldata params) external payable returns(uint256);
}
interface IPancakeQuoter {
    function quoteExactOutput(bytes calldata path,uint256 amountOut) external returns(uint256,uint160[] memory,uint32[] memory,uint256);
}

contract BscPancakeRoutes {
    using SafeERC20 for IERC20;
    address private constant V2=0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address private constant V3=0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    address private constant QUOTER=0xB048Bbc1Ee6b733FFfCFb9e9CeF7375518e25997;
    address private immutable self=address(this);
    error InvalidPancakePath();
    error PancakeAccounting();
    event PancakeSwapSettled(address indexed router,address indexed tokenIn,address indexed tokenOut,uint256 spent,uint256 received);

    constructor(){
        if(block.chainid!=56||
           V2.codehash!=0x69aef35de7236f9ae83edadff736f01ea40edd8919b2e73d87dea5d3255b8c3e||
           V3.codehash!=0x61002a11263b2c38ff8d5ded90a655987ed98f171a31840ee0014dd7052bccda||
           QUOTER.codehash!=0x2734833b7d2a656d4797f4a7d959314654749a7424ec473267613ff26424138a)
            revert InvalidPancakePath();
    }

    function _path(PoolKey[] calldata hops,address src,address dst,bool exactIn)
        private pure returns(address router,address[] memory tokens,bytes memory packed)
    {
        if(src==dst||hops.length==0||hops.length>2)revert InvalidPancakePath();
        router=address(hops[0].hooks);
        if(router!=V2&&router!=V3)revert InvalidPancakePath();
        tokens=new address[](hops.length+1);
        tokens[0]=src;
        packed=abi.encodePacked(src);
        for(uint256 i;i<hops.length;++i){
            PoolKey calldata h=hops[i];
            address a=Currency.unwrap(h.currency0);
            address b=Currency.unwrap(h.currency1);
            if(a==address(0)||a>=b||address(h.hooks)!=router||(a!=tokens[i]&&b!=tokens[i]))revert InvalidPancakePath();
            address next=a==tokens[i]?b:a;
            if(i+1==hops.length){
                if(next!=dst)revert InvalidPancakePath();
            }else if(next==dst||(next!=BscConfig.WBNB&&next!=BscConfig.USDT))revert InvalidPancakePath();
            tokens[i+1]=next;
            if(router==V2){
                if(h.fee!=2500||h.tickSpacing!=0)revert InvalidPancakePath();
            }else{
                if(!((h.fee==100&&h.tickSpacing==1)||(h.fee==500&&h.tickSpacing==10)||
                     (h.fee==2500&&h.tickSpacing==50)||(h.fee==10000&&h.tickSpacing==200)))revert InvalidPancakePath();
                packed=exactIn?abi.encodePacked(packed,h.fee,next):abi.encodePacked(next,h.fee,packed);
            }
        }
    }

    function exchange(PoolKey[] calldata hops,Currency input,Currency output,uint256 amount,
        bool exactIn,bool deferDebt,address recipient) external returns(uint256)
    {
        if(address(this)==self||amount==0||amount>uint128(type(int128).max)||recipient==address(0))revert InvalidPancakePath();
        address src=input.isAddressZero()?BscConfig.WBNB:Currency.unwrap(input);
        address dst=output.isAddressZero()?BscConfig.WBNB:Currency.unwrap(output);
        (address router,address[] memory tokens,bytes memory packed)=_path(hops,src,dst,exactIn);
        uint256 debit=amount;
        if(!exactIn){
            if(router==V2)debit=IPancakeV2(V2).getAmountsIn(amount,tokens)[0];
            else (debit,,,)=IPancakeQuoter(QUOTER).quoteExactOutput(packed,amount);
            if(debit==0||debit>uint128(type(int128).max))revert PancakeAccounting();
        }
        if(deferDebt)IPoolManager(BscConfig.MANAGER).take(input,address(this),debit);
        if(input.isAddressZero())IBscWrapped(src).deposit{value:debit}();
        IERC20 sold=IERC20(src);
        uint256 beforeIn=sold.balanceOf(address(this));
        uint256 beforeOut=IERC20(dst).balanceOf(address(this));
        if(beforeIn<debit)revert PancakeAccounting();
        sold.forceApprove(router,debit);
        uint256 reported;
        bool treasurySwap=dst==BscConfig.USDT&&exactIn&&!deferDebt&&recipient!=address(this);
        if(treasurySwap&&router==V2){
            IPancakeV2(V2).swapExactTokensForTokensSupportingFeeOnTransferTokens(debit,1,tokens,address(this),block.timestamp);
        }else if(router==V2){
            uint256[] memory values=exactIn?
                IPancakeV2(V2).swapExactTokensForTokens(debit,1,tokens,address(this),block.timestamp):
                IPancakeV2(V2).swapTokensForExactTokens(amount,debit,tokens,address(this),block.timestamp);
            reported=exactIn?values[values.length-1]:values[0];
        }else{
            IPancakeV3.Swap memory params=IPancakeV3.Swap(packed,address(this),block.timestamp,amount,exactIn?1:debit);
            reported=exactIn?IPancakeV3(V3).exactInput(params):IPancakeV3(V3).exactOutput(params);
        }
        sold.forceApprove(router,0);
        uint256 credit=IERC20(dst).balanceOf(address(this))-beforeOut;
        uint256 remaining=sold.balanceOf(address(this));
        if(credit==0||sold.allowance(address(this),router)!=0||remaining<beforeIn-debit)revert PancakeAccounting();
        if(!treasurySwap&&(remaining!=beforeIn-debit||
            (exactIn?reported!=credit:(credit!=amount||reported!=debit))))revert PancakeAccounting();
        if(output.isAddressZero())IBscWrapped(dst).withdraw(credit);
        if(recipient!=address(this))output.transfer(recipient,credit);
        emit PancakeSwapSettled(router,src,dst,debit,credit);
        return exactIn?credit:debit;
    }
}
