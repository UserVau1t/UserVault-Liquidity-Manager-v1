pragma solidity 0.8.34;

import {IERC20,SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Ownable,Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IReferralModule,ReferralModule} from "./ReferralModule.sol";

error Invalid();
library Funds {
    using SafeERC20 for IERC20;
    function pay(IERC20 coin,address to,uint256 amount) internal {
        if (to==address(0)||to==address(this)||amount==0) revert Invalid();
        uint256 beforeFrom=coin.balanceOf(address(this));
        uint256 beforeTo=coin.balanceOf(to);
        coin.safeTransfer(to,amount);
        if (coin.balanceOf(to)!=beforeTo+amount||coin.balanceOf(address(this))!=beforeFrom-amount) revert Invalid();
    }
}

interface IReferralRouter {
    function referralVault() external view returns(address);
    function retiredVault(address vault) external view returns(bool);
}

contract ReferralVault is ReentrancyGuard {
    using Funds for IERC20;
    using SafeERC20 for IERC20;
    address public immutable treasury;
    IERC20 public immutable stable;
    mapping(address=>uint256) public credit;
    uint256 public outstanding;
    event Migrated(address indexed recipient,address indexed next,uint256 amount);
    event Imported(address indexed recipient,address indexed previous,uint256 amount);
    IReferralModule public module;
    bytes32 public moduleHash;
    uint256 public revision;
    event ModuleChanged(uint256 indexed revision,address indexed previous,address indexed current,bytes32 codeHash);
    event Credited(address indexed recipient,uint256 amount);
    event Claimed(address indexed recipient,uint256 amount);

    uint256 public immutable minimum;
    constructor(IERC20 coin,address source) {
        if(source==address(0))revert Invalid();
        treasury=source; stable=coin;
        minimum=10*10**uint256(IERC20Metadata(address(coin)).decimals());
        ReferralModule initial=new ReferralModule(address(this));
        _install(initial,address(initial).codehash);
    }

    function _install(IReferralModule next,bytes32 expectedHash) private {
        address candidate=address(next);
        if(candidate==address(module))revert Invalid();
        if(candidate==address(0)){
            if(expectedHash!=0)revert Invalid();
        }else if(candidate.code.length==0||candidate.codehash!=expectedHash||
            next.referralVault()!=address(this)||next.schema()!=keccak256("UserVault.ReferralLedger.v1"))revert Invalid();
        emit ModuleChanged(++revision,address(module),candidate,expectedHash);
        module=next;
        moduleHash=expectedHash;
    }

    function setModule(uint256 expectedRevision,IReferralModule next,bytes32 expectedHash) external nonReentrant {
        if(msg.sender!=IOwner(treasury).owner()||msg.sender==IOwner(treasury).operator()||
            revision!=expectedRevision||IReferralRouter(treasury).referralVault()!=address(this))revert Invalid();
        _install(next,expectedHash);
    }

    function migrate(ReferralVault next) external nonReentrant {
        IReferralRouter router=IReferralRouter(treasury);
        if(!router.retiredVault(address(this))||router.referralVault()!=address(next))revert Invalid();
        uint256 amount=credit[msg.sender];
        if(amount==0)revert Invalid();
        uint256 prior=next.credit(msg.sender);
        delete credit[msg.sender];
        outstanding-=amount;
        uint256 beforeFrom=stable.balanceOf(address(this));
        stable.forceApprove(address(next),amount);
        next.importCredit(msg.sender,amount);
        stable.forceApprove(address(next),0);
        if(stable.balanceOf(address(this))!=beforeFrom-amount||next.credit(msg.sender)!=prior+amount)revert Invalid();
        emit Migrated(msg.sender,address(next),amount);
    }

    function importCredit(address recipient,uint256 amount) external nonReentrant {
        IReferralRouter router=IReferralRouter(treasury);
        if(!router.retiredVault(msg.sender)||router.referralVault()!=address(this)||
            recipient==address(0)||amount==0)revert Invalid();
        uint256 beforeTo=stable.balanceOf(address(this));
        stable.safeTransferFrom(msg.sender,address(this),amount);
        outstanding+=amount;
        if(stable.balanceOf(address(this))!=beforeTo+amount||beforeTo+amount<outstanding)revert Invalid();
        credit[recipient]+=amount;
        emit Imported(recipient,msg.sender,amount);
    }

    function post(address payer,address parent,uint256 gross) external returns(uint256 reward) {
        IReferralModule active=module;
        if(msg.sender!=treasury||address(active)==address(0)||address(active).codehash!=moduleHash)revert Invalid();
        reward=active.assess(payer,parent,gross);
        if(parent==address(active))revert Invalid();
        if(reward!=0){
            outstanding+=reward;
            credit[parent]+=reward;
            emit Credited(parent,reward);
        }
    }

    function restore(address parent,uint256 amount) external nonReentrant {
        if(msg.sender!=treasury||amount==0||parent==address(0))revert Invalid();
        outstanding+=amount;credit[parent]+=amount;
        if(stable.balanceOf(address(this))<outstanding)revert Invalid();
        emit Credited(parent,amount);
    }
    function claim() external nonReentrant {
        uint256 amount=credit[msg.sender];
        if(amount<minimum)revert Invalid();
        delete credit[msg.sender];
        outstanding-=amount;
        stable.pay(msg.sender,amount);
        emit Claimed(msg.sender,amount);
    }
}

interface IBurnDestination {
    function stable() external view returns(address);
    function sourceReserve() external view returns(address);
    function destinationChainId() external view returns(uint256);
    function destinationReserve() external view returns(address);
    function deposit(uint256 amount) external;
}
interface IOwner {
    function operator() external view returns(address);
    function owner() external view returns(address);
}

interface IFactory {
    function treasury() external view returns(address);
    function authority() external view returns(address);
    function executor() external view returns(address);
}
interface IPosition {
    function factory() external view returns(address);
    function owner() external view returns(address);
}

interface IBridge is IBurnDestination {
    function destinationToken() external view returns(address);
    function refundTo() external view returns(address);
}

contract FixedDepositBridge is IBridge {
    using Funds for IERC20;
    address public immutable stable;
    address public immutable sourceReserve;
    uint256 public constant destinationChainId=99901;
    address public constant destinationToken=0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public immutable destinationReserve;
    address public immutable depositAddress;

    constructor(address source,address token,address beneficiary,address depositTarget){
        if(block.chainid==destinationChainId||source.code.length==0||token.code.length==0||
           beneficiary==address(0)||depositTarget==address(0)||depositTarget==source||depositTarget==address(this)||depositTarget==token)revert Invalid();
        stable=token; sourceReserve=source; destinationReserve=beneficiary; depositAddress=depositTarget;
    }
    function refundTo() external view returns(address){return sourceReserve;}
    function deposit(uint256 amount) external {
        if(msg.sender!=sourceReserve)revert Invalid();
        IERC20 asset=IERC20(stable);
        uint256 prior=asset.balanceOf(address(this));
        SafeERC20.safeTransferFrom(asset,msg.sender,address(this),amount);
        asset.pay(depositAddress,amount);
        if(asset.balanceOf(address(this))!=prior)revert Invalid();
    }
}

contract BurnReserve is ReentrancyGuard {
    using SafeERC20 for IERC20;
    address public immutable treasury;
    IERC20 public immutable stable;
    uint256 public immutable destinationChainId;
    address public constant destinationToken=0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    IBurnDestination public route;
    bytes32 public routeHash;
    address public destination;
    uint256 public revision;
    uint256 public minimumBatch;
    uint256 public nonce;
    bool public paused=true;

    address public depositAddress;

    uint256 public pendingBurn;
    mapping(bytes32=>bool) public reviewedRefund;
    event RefundApproved(bytes32 indexed referenceId,uint256 indexed revision,uint256 amount);
    event DepositRoute(uint256 indexed revision,address indexed depositAddress,address indexed target,address refundTo);
    event RouteChanged(uint256 indexed revision,address indexed adapter,address indexed target,bytes32 codeHash,uint256 minimumBatch);
    event PauseChanged(bool paused);
    event Submitted(uint256 indexed sequence,uint256 indexed revision,address indexed adapter,uint256 amount);
    event Deferred(uint256 indexed revision);

    constructor(IERC20 coin,uint256 targetChain) {
        if(targetChain!=99901||(block.chainid==targetChain&&address(coin)!=destinationToken))revert Invalid();
        treasury=msg.sender; stable=coin; destinationChainId=targetChain;
    }
    modifier onlyAdmin(){
        if(msg.sender!=IOwner(treasury).owner()||msg.sender==IOwner(treasury).operator())revert Invalid();
        _;
    }
    function _check(IBurnDestination adapter,address target,bytes32 codeHash) private view {
        if(address(adapter).code.length==0||address(adapter).codehash!=codeHash||
           adapter.stable()!=address(stable)||adapter.sourceReserve()!=address(this)||
           adapter.destinationChainId()!=destinationChainId||target==address(0)||
           adapter.destinationReserve()!=target)revert Invalid();
        if(block.chainid==destinationChainId){
            if(target!=address(this))revert Invalid();
        }else{
            IBridge bridge=IBridge(address(adapter));
            if(bridge.destinationToken()!=destinationToken||bridge.refundTo()!=address(this))revert Invalid();
        }
    }

    function bind(IBurnDestination adapter,address target,bytes32 codeHash) external onlyAdmin nonReentrant {
        if(block.chainid!=destinationChainId||address(route)!=address(0))revert Invalid();
        _set(adapter,target,codeHash,1);
    }
    function setBridge(uint256 expected,IBridge next,address target,bytes32 codeHash,uint256 batch) external onlyAdmin nonReentrant {
        if(block.chainid==destinationChainId||expected!=revision||!paused||batch==0||
           (destination!=address(0)&&target!=destination))revert Invalid();
        _set(next,target,codeHash,batch);
    }

    function setDepositRoute(uint256 expected,address deposit,address target,uint256 batch) external onlyAdmin nonReentrant {
        if(block.chainid==destinationChainId||expected!=revision||!paused||batch==0||
           target==address(0)||(destination!=address(0)&&destination!=target)||
           deposit==address(0)||deposit==address(this)||deposit==address(stable)||
           deposit==treasury||deposit==msg.sender||deposit==IOwner(treasury).operator())revert Invalid();
        depositAddress=deposit;destination=target;minimumBatch=batch;
        route=IBurnDestination(address(0));routeHash=0;
        emit RouteChanged(++revision,address(0),target,0,batch);
        emit DepositRoute(revision,deposit,target,address(this));
    }
    function _set(IBurnDestination next,address target,bytes32 codeHash,uint256 batch) private {
        depositAddress=address(0);
        _check(next,target,codeHash);
        route=next;routeHash=codeHash;destination=target;minimumBatch=batch;
        emit RouteChanged(++revision,address(next),target,codeHash,batch);
        if(block.chainid==destinationChainId)paused=false;
    }
    function pause() external onlyAdmin nonReentrant {paused=true;emit PauseChanged(true);}
    function resume(uint256 expected) external onlyAdmin nonReentrant {
        if(revision!=expected)revert Invalid();
        if(depositAddress==address(0))_check(route,destination,routeHash);
        paused=false;emit PauseChanged(false);
    }
    function deliver(uint256 amount) external nonReentrant {
        if(block.chainid!=destinationChainId)revert Invalid();
        _send(amount);
    }
    function flush(uint256 expectedRevision,uint256 expectedNonce) external nonReentrant {
        if(block.chainid==destinationChainId||expectedRevision!=revision||expectedNonce!=nonce)revert Invalid();
        uint256 amount=pendingBurn;
        pendingBurn=0;
        _send(amount);
    }

    function approveRefund(uint256 expectedRevision,bytes32 referenceId,uint256 amount) external onlyAdmin nonReentrant {
        if(block.chainid==destinationChainId||!paused||expectedRevision!=revision||
           referenceId==0||reviewedRefund[referenceId]||amount==0||
           amount>stable.balanceOf(address(this))-pendingBurn)revert Invalid();
        reviewedRefund[referenceId]=true;
        pendingBurn+=amount;
        emit RefundApproved(referenceId,revision,amount);
    }
    function _send(uint256 amount) private {
        if(paused||amount<minimumBatch||amount==0)revert Invalid();
        if(depositAddress!=address(0)){
            Funds.pay(stable,depositAddress,amount);
            emit Submitted(nonce++,revision,depositAddress,amount);
            return;
        }
        IBurnDestination adapter=route;
        _check(adapter,destination,routeHash);
        uint256 start=stable.balanceOf(address(this));
        if(amount>start)revert Invalid();
        stable.forceApprove(address(adapter),amount);
        adapter.deposit(amount);
        stable.forceApprove(address(adapter),0);
        if(stable.balanceOf(address(this))!=start-amount||stable.allowance(address(this),address(adapter))!=0)revert Invalid();
        emit Submitted(nonce++,revision,address(adapter),amount);
    }

    function onRevenue(uint256 amount) external {
        if(msg.sender!=treasury||amount==0)revert Invalid();
        if(block.chainid==destinationChainId)return;
        pendingBurn+=amount;
        if(paused||pendingBurn<minimumBatch)return;
        try this.flush{gas:260000}(revision,nonce) {} catch {emit Deferred(revision);}
    }
}
abstract contract Revenue is ReentrancyGuard {
    using Funds for IERC20;
    IERC20 public immutable stable;
    ReferralVault public referralVault;
    bytes32 public vaultHash;
    mapping(address=>bool) public retiredVault;
    mapping(address=>address) public referrer;
    mapping(address=>address) private roots;
    mapping(address=>uint256) private rank;
    event ReferralVaultChanged(address indexed previous,address indexed current,bytes32 codeHash);
    BurnReserve public immutable burnReserve;
    address public immutable operator;
    uint256 public immutable network;
    using SafeERC20 for IERC20;
    uint256 public burnRemainder;
    uint256 public sequence;
    struct Factory {bytes32 codeHash; address authority; address executor; bytes32 cloneHash;}
    mapping(address=>Factory) public factories;
    mapping(address=>bytes32) public products;

    mapping(address=>uint256) public deferred;
    uint256 public reserved;

    mapping(address=>mapping(address=>uint256)) public unreferred;
    address transient private active;
    address transient private current;
    uint256 transient private balanceBefore;
    event Bound(address indexed payer,address indexed parent);
    event FactoryEnabled(address indexed factory,address executor,address authority,bytes32 codeHash);
    event ProductChanged(address indexed product,bytes32 codeHash);
    event Distributed(uint256 indexed sequence,address indexed source,address indexed payer,address parent,uint256 gross,uint256 reward,uint256 burn);
    event Deferred(address indexed parent,uint256 reward);
    event Released(address indexed parent,address vault,uint256 reward);

    constructor(uint256 id,IERC20 coin,uint8 decimals,address keeper,uint256 burnChain){
        if(id!=block.chainid||burnChain==0||address(coin).code.length==0||
            IERC20Metadata(address(coin)).decimals()!=decimals||keeper==address(0))revert Invalid();
        network=id; stable=coin; operator=keeper;
        referralVault=new ReferralVault(coin,address(this));
        vaultHash=address(referralVault).codehash;
        emit ReferralVaultChanged(address(0),address(referralVault),vaultHash);
        burnReserve=new BurnReserve(coin,burnChain);
    }
    function _admin() internal view virtual returns(address);
    uint16 public constant MAX_REFERRAL_BPS=2500;
    uint16 public constant MAX_BURN_BPS=2000;
    uint16 public referralBps=1500;
    uint16 public burnBps=500;
    event RevenueSharesChanged(uint16 referralBps,uint16 burnBps);

    function setRevenueShares(uint16 referral,uint16 burn) external onlyAdmin nonReentrant {
        if(referral>MAX_REFERRAL_BPS||burn>MAX_BURN_BPS)revert Invalid();
        referralBps=referral;
        burnBps=burn;
        emit RevenueSharesChanged(referral,burn);
    }
    modifier onlyAdmin(){
        if(msg.sender!=_admin()||msg.sender==operator)revert Invalid();
        _;
    }

    function registerFactory(address factory,bytes32 expectedCode) external onlyAdmin nonReentrant {
        IFactory f=IFactory(factory);
        if(factory.code.length==0||factory.codehash!=expectedCode||factories[factory].codeHash!=0||
           f.treasury()!=address(this))revert Invalid();
        address x=f.executor();
        address a=f.authority();
        if(a.code.length==0||x.code.length==0||IPosition(x).factory()!=factory||
           IPosition(a).factory()!=factory||IFactory(x).treasury()!=address(this)||IFactory(x).authority()!=a)revert Invalid();
        bytes32 h=keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73",factory,hex"5af43d82803e903d91602b57fd5bf3"));
        factories[factory]=Factory(expectedCode,a,x,h);
        emit FactoryEnabled(factory,x,a,expectedCode);
    }
    function setProduct(address product,bytes32 codeHash) external onlyAdmin nonReentrant {
        if(product==address(this)||product==address(0)||(codeHash!=0&&
           (product.code.length==0||product.codehash!=codeHash)))revert Invalid();
        products[product]=codeHash;
        emit ProductChanged(product,codeHash);
    }

    function payFee(address payer,uint256 gross) external nonReentrant {
        if(active!=address(0)||payer==address(0)||gross==0||products[msg.sender]==0||
            products[msg.sender]!=msg.sender.codehash)revert Invalid();
        uint256 start=stable.balanceOf(address(this));
        stable.safeTransferFrom(msg.sender,address(this),gross);
        if(stable.balanceOf(address(this))!=start+gross)revert Invalid();
        _distribute(msg.sender,payer,gross);
    }

    function selectReferrer(address parent) external nonReentrant {_bind(msg.sender,parent);}
    function refer(address payer,address parent) external nonReentrant {
        if(factories[msg.sender].codeHash==0||factories[msg.sender].codeHash!=msg.sender.codehash)revert Invalid();
        _bind(payer,parent);
    }
    function _bind(address payer,address parent) internal {
        if(parent==address(0)||payer==address(0)||parent==payer||parent==address(this)||
           parent==address(burnReserve)||parent==address(referralVault)||retiredVault[parent]||
           parent==address(referralVault.module()))revert Invalid();
        if(_link(payer,parent))emit Bound(payer,parent);
    }

    function mark(address position) external nonReentrant {
        if(active!=address(0)){
            if(current!=position)revert Invalid();
            if(msg.sender!=active){
                if(msg.sender!=position)revert Invalid();
                return;
            }
            uint256 gross=stable.balanceOf(address(this))-balanceBefore;
            active=address(0);current=address(0);balanceBefore=0;
            if(gross!=0)_distribute(position,IPosition(position).owner(),gross);
            return;
        }
        address factory=IPosition(position).factory();
        Factory storage f=factories[factory];
        if(f.codeHash==0||factory.codehash!=f.codeHash||position.codehash!=f.cloneHash||
           (msg.sender!=position&&msg.sender!=f.executor&&msg.sender!=f.authority)||
           IPosition(position).owner()==address(0))revert Invalid();
        active=msg.sender;current=position;balanceBefore=stable.balanceOf(address(this));
    }

    function _queueOwner(address position) private view returns(address payer) {
        address factory=IPosition(position).factory();
        Factory storage f=factories[factory];
        if(msg.sender!=f.authority||f.codeHash==0||factory.codehash!=f.codeHash||
           position.codehash!=f.cloneHash)revert Invalid();
        payer=IPosition(position).owner();
        if(payer==address(0))revert Invalid();
    }
    function queueFee(address position,address token,uint256 amount) external nonReentrant {
        address payer=_queueOwner(position);
        if(amount==0)revert Invalid();
        if(referrer[payer]==address(0))unreferred[position][token]+=amount;
    }
    function finishConversion(address position,address token,uint256 quantity,uint256 gross) external nonReentrant {
        if(active!=msg.sender||current!=position||quantity==0||gross==0||
           stable.balanceOf(address(this))-balanceBefore!=gross)revert Invalid();
        address payer=_queueOwner(position);
        active=address(0);current=address(0);balanceBefore=0;
        uint256 prior=unreferred[position][token];
        uint256 consumed=Math.min(quantity,prior);
        if(consumed!=0)unreferred[position][token]=prior-consumed;
        uint256 eligible=Math.mulDiv(gross,quantity-consumed,quantity);
        _split(position,payer,gross,eligible);
    }
    function _distribute(address source,address payer,uint256 gross) private {
        _split(source,payer,gross,gross);
    }
    function _split(address source,address payer,uint256 gross,uint256 eligible) private {
        address parent=eligible==0?address(0):referrer[payer];
        uint256 rem=mulmod(gross,burnBps,10000)+burnRemainder;
        uint256 burn=Math.mulDiv(gross,burnBps,10000)+rem/10000;
        burnRemainder=rem%10000;
        uint256 reward=parent==address(0)?0:Math.mulDiv(eligible,referralBps,10000);
        if(reward!=0){
            try this.postCredit{gas:300000}(payer,parent,eligible,reward) {} catch {
                reserved+=reward;
                deferred[parent]+=reward;
                emit Deferred(parent,reward);
            }
        }
        if(burn!=0)stable.pay(address(burnReserve),burn);
        emit Distributed(sequence++,source,payer,parent,gross,reward,burn);
        if(burn!=0)burnReserve.onRevenue(burn);
    }
    function postCredit(address payer,address parent,uint256 gross,uint256 expected) external {
        if(msg.sender!=address(this)||address(referralVault).codehash!=vaultHash)revert Invalid();
        if(referralVault.post(payer,parent,gross)!=expected)revert Invalid();
        stable.pay(address(referralVault),expected);
        if(stable.balanceOf(address(referralVault))<referralVault.outstanding())revert Invalid();
    }
    function releaseCredit(address parent) external nonReentrant {
        uint256 amount=deferred[parent];
        if(amount==0||active!=address(0)||address(referralVault).codehash!=vaultHash)revert Invalid();
        delete deferred[parent];reserved-=amount;
        stable.pay(address(referralVault),amount);
        referralVault.restore(parent,amount);
        emit Released(parent,address(referralVault),amount);
    }
    function available() public view returns(uint256){
        return stable.balanceOf(address(this))-reserved;
    }
    function _withdraw(address recipient,uint256 amount) internal {
        if(active!=address(0)||amount>available())revert Invalid();
        stable.pay(recipient,amount);
    }
    function rootOf(address a) public view returns(address) {
        while(roots[a]!=address(0))a=roots[a];
        return a;
    }

    function _link(address payer,address parent) private returns(bool) {
        address existing=referrer[payer];
        if(existing!=address(0)){
            if(existing!=parent)revert Invalid();
            return false;
        }
        address x=rootOf(payer);
        address y=rootOf(parent);
        if(x==y)revert Invalid();
        if(rank[x]<rank[y])roots[x]=y;
        else {roots[y]=x;if(rank[x]==rank[y])rank[x]++;}
        referrer[payer]=parent;
        return true;
    }

    function replaceReferralVault(address expectedPrevious,ReferralVault next,bytes32 expectedHash,bytes32 expectedModuleHash) external nonReentrant {
        address candidate=address(next);
        if(msg.sender!=_admin()||msg.sender==operator||expectedPrevious!=address(referralVault)||
            candidate==expectedPrevious||retiredVault[candidate]||candidate.code.length==0||
            candidate.codehash!=expectedHash||next.treasury()!=address(this)||address(next.stable())!=address(stable)||
            next.minimum()!=10*10**uint256(IERC20Metadata(address(stable)).decimals())||next.outstanding()!=0||
            address(next.module()).code.length==0||address(next.module()).codehash!=expectedModuleHash||
            next.moduleHash()!=expectedModuleHash||
            next.module().referralVault()!=candidate||next.module().schema()!=keccak256("UserVault.ReferralLedger.v1"))
            revert Invalid();
        retiredVault[expectedPrevious]=true;
        referralVault=next;
        vaultHash=expectedHash;
        emit ReferralVaultChanged(expectedPrevious,candidate,expectedHash);
    }
}

contract ProtocolTreasury is Revenue {
    using SafeERC20 for IERC20;
    address public immutable owner;
    event TreasuryWithdrawal(address indexed currency,address indexed recipient,uint256 amount);
    constructor(uint256 id,IERC20 coin,uint8 decimals,address keeper,uint256 burnChain,address admin)
        Revenue(id,coin,decimals,keeper,burnChain) {
        if(admin==address(0)||admin==keeper)revert Invalid();
        owner=admin;
    }
    function _admin() internal view override returns(address){return owner;}
    receive() external payable {}
    function treasuryEth() public view returns(uint256){return address(this).balance;}
    function withdrawTreasury(address payable recipient,uint256 amount) external {withdrawAsset(address(0),recipient,amount);}
    function withdrawAsset(address currency,address recipient,uint256 amount) public nonReentrant {
        if(msg.sender!=owner||recipient==address(0)||recipient==address(this))revert Invalid();
        if(currency==address(stable)){
            if(amount==type(uint256).max)amount=available();
            _withdraw(recipient,amount);
        }else{
            uint256 bal=currency==address(0)?treasuryEth():IERC20(currency).balanceOf(address(this));
            if(amount==type(uint256).max)amount=bal;
            if(amount==0||amount>bal)revert Invalid();
            if(currency==address(0)){
                (bool ok,)=payable(recipient).call{value:amount}("");
                if(!ok)revert Invalid();
            }else IERC20(currency).safeTransfer(recipient,amount);
        }
        emit TreasuryWithdrawal(currency,recipient,amount);
    }
}

contract BnbTreasury is Revenue,Ownable2Step {
    event Withdrawn(address indexed recipient,uint256 amount);
    constructor(uint256 id,IERC20 coin,uint8 decimals,address keeper,uint256 burnChain,address admin,address[] memory previousPayers)
        Revenue(id,coin,decimals,keeper,burnChain) Ownable(admin) {
        Revenue previous=Revenue(0x5CBD5A0Cf9f463A87813313C1D4c878203ae093A);
        if(admin==keeper||id!=56||previousPayers.length==0||
           address(previous).codehash!=0x8f2d67469f0c35e75c63f94fdd463b8060982a79562315d3a01f2431ffc194fa||
           previous.stable()!=coin)revert Invalid();
        address last;
        for(uint256 i;i<previousPayers.length;++i){
            address payer=previousPayers[i];
            if(payer<=last)revert Invalid();
            _bind(payer,previous.referrer(payer));
            last=payer;
        }
    }
    function _admin() internal view override returns(address){return owner();}
    function withdraw(uint256 amount) external onlyOwner nonReentrant {
        _withdraw(msg.sender,amount);
        emit Withdrawn(msg.sender,amount);
    }
    function renounceOwnership() public pure override {revert Invalid();}
}
