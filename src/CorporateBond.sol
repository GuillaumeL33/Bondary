// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {BondaryFeeCollector} from "./BondaryFeeCollector.sol";
import {IERC3643, ICompliance, IIdentity, IIdentityRegistry} from "./interfaces/IERC3643.sol";

interface IRecoveryRegistry {
    function recoverSingle(address lost, address destination, address identity) external;
}

interface ILegacyEscrow {
    function nextOrderId() external view returns (uint256);
    function paused() external view returns (bool);
    function orders(uint256) external view returns (address, address, uint256, uint256, uint256, uint256, bool);
}

/// @dev Shared layout for the proxy implementation and its fixed configuration
/// module. Keep fields in proxy order, including the reserved gap.
abstract contract BondStorage is
    Initializable,
    ERC20Upgradeable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable
{

    // -------------------------------------------------------------------------
    //  Constantes
    // -------------------------------------------------------------------------

    bytes32 public constant ADMIN_ROLE  = keccak256("ADMIN_ROLE");
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant AGENT_ROLE  = keccak256("AGENT_ROLE");

    uint256 public constant BPS_DENOMINATOR  = 10_000;
    uint256 public constant YEAR_IN_SECONDS  = 365 days;
    uint256 public constant MAX_BATCH_SIZE   = 200;
    uint256 public constant PRECISION        = 1e18;
    string  public constant TOKEN_VERSION    = "1.1.0-erc3643";

    uint256 public constant UPGRADE_DELAY              = 7 days;
    uint256 public constant AGENT_MINT_CAP_BPS         = 100;     // 1.0% par jour
    uint256 public constant EMERGENCY_REDEMPTION_DELAY = 7 days;
    uint256 public constant EMERGENCY_GRACE_PERIOD     = 30 days;

    // -------------------------------------------------------------------------
    //  Storage
    // -------------------------------------------------------------------------

    CorporateBond.BondTerms public terms;
    CorporateBond.State public state;

    mapping(address => uint256) public subscriptions;
    mapping(address => uint256) public paymentDeposited;
    mapping(address => bool)    public allocationClaimed;
    uint256 public totalSubscribed;
    uint256 public totalPaymentReceived;

    uint256 public issueDate;
    uint256 public nextCouponDate;
    uint256 public couponsPaid;

    uint256 public totalCouponPerToken;
    uint256 public couponEligibleSupply;
    mapping(address => uint256) internal _couponCheckpoint;
    mapping(address => uint256) internal _pendingCoupons;

    uint256 public redemptionRate;

    uint256 public earlyBuybackPool;
    uint256 public earlyBuybackRate;

    uint256 public setupFeeBps;
    uint256 public platformCouponFeeBps;
    BondaryFeeCollector public feeCollector;

    string internal _tokenName;
    string internal _tokenSymbol;
    address internal _tokenOnchainID;
    IIdentityRegistry internal _identityRegistry;
    ICompliance internal _tokenCompliance;
    mapping(address => bool) internal _frozen;
    mapping(address => uint256) internal _frozenTokens;
    bool internal _forcedTransferInProgress;

    address public pendingUpgradeImpl;
    uint256 public pendingUpgradeTimestamp;

    // --- H1 storage additions
    uint256 internal _agentMintWindowStart;
    uint256 internal _agentMintInWindow;
    bool public finalCouponPaid;
    uint256 public proposedEmergencyRedemptionRate;
    uint256 public proposedEmergencyRedemptionTimestamp;

    // Carry fractional payment units across transfers and coupon claims.
    mapping(address => uint256) internal _couponRemainder;
    // Only new issues have complete coupon accounting from inception.
    bool internal _trackFractions;
    uint256 public unallocatedCouponUnits;
    mapping(address => bool) internal _listed;
    address[] internal _participants;
    address[] internal _heap;
    uint256 internal _cursor;
    // A nonzero entry stores the maturity balance plus one, including zero holders.
    mapping(address => uint256) internal _recordDate;
    address[] internal _recordAccounts;
    uint256 internal _recordCursor;
    uint256 public defaultSupply;
    uint256 public recoveredPerBond;
    mapping(address => uint256) public redeemedInDefault;
    mapping(address => uint256) public recoveryPaid;
    // Custody protection survives revocation of the fee notification role.
    mapping(address => bool) internal _custodian;
    mapping(address => uint256) internal _clearedOrders;
    uint256[29] private __gap;

    error FailedIssue();
    error ProtectedEscrow();

    function _freezePartialTokens(address userAddress, uint256 amount) internal {
        if (_protected(userAddress)) revert ProtectedEscrow();
        require(userAddress != address(0), "Bond: zero user");
        require(balanceOf(userAddress) >= _frozenTokens[userAddress] + amount, "Bond: amount exceeds balance");
        _frozenTokens[userAddress] += amount;
        emit IERC3643.TokensFrozen(userAddress, amount);
    }

    function _protected(address account) internal view returns (bool) {
        return account != address(0) && (_custodian[account] ||
            feeCollector.hasRole(keccak256("AUTHORIZED_SOURCE_ROLE"), account));
    }

    event RecoveryFunded(uint256 amount, uint256 cumulativePerBond);
    event RecoveryClaimed(address indexed holder, uint256 amount);

    using SafeERC20 for IERC20;
    error InexactPayment();

    // Only fixed-balance, exact-transfer assets are supported. Check both ends
    // of every transfer, including fees paid directly to the collector.
    function _payExact(address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        IERC20 token = IERC20(terms.paymentToken);
        uint256 debit = token.balanceOf(from);
        uint256 credit = token.balanceOf(to);
        if (from == address(this)) token.safeTransfer(to, amount);
        else token.safeTransferFrom(from, to, amount);
        if (token.balanceOf(from) != debit - amount || token.balanceOf(to) != credit + amount)
            revert InexactPayment();
    }

    function _weight(address holder) internal view returns (uint256) {
        uint256 record = _recordDate[holder];
        return record == 0 ? balanceOf(holder) : record - 1;
    }

    function _record(address holder) internal {
        if (_recordDate[holder] == 0) {
            _recordDate[holder] = balanceOf(holder) + 1;
            _recordAccounts.push(holder);
        }
    }

    function _accrueCoupon(address account) internal {
        uint256 checkpoint = _couponCheckpoint[account];
        if (totalCouponPerToken > checkpoint) {
            _creditCoupon(account, _weight(account) * (totalCouponPerToken - checkpoint));
            _couponCheckpoint[account] = totalCouponPerToken;
        }
    }

    function _creditCoupon(address account, uint256 scaled) internal {
        scaled += _couponRemainder[account];
        if (_trackFractions) {
            unallocatedCouponUnits -= scaled / PRECISION;
            if (!_listed[account] && scaled % PRECISION != 0) {
                _listed[account] = true;
                _participants.push(account);
            }
        }
        _pendingCoupons[account] += scaled / PRECISION;
        _couponRemainder[account] = scaled % PRECISION;
    }

    event CouponUnitAssigned(address indexed holder);

    // -------------------------------------------------------------------------
    //  Events
    // -------------------------------------------------------------------------

    event Subscribed(address indexed investor, uint256 bonds, uint256 payment);
    event SubscriptionCancelled(address indexed investor, uint256 bonds, uint256 refund);
    event AllocationClaimed(address indexed investor, uint256 bonds);
    event BondActivated(uint256 totalBonds, uint256 totalRaised, uint256 setupFee);
    event BondFailed();
    event RefundClaimed(address indexed investor, uint256 amount);
    event CouponPaid(uint256 indexed period, uint256 totalAmount, uint256 platformFee);
    event FinalCouponPaid(uint256 indexed period, uint256 stubPeriod, uint256 totalAmount, uint256 platformFee);
    event CouponsClaimed(address indexed investor, uint256 amount);
    event BulletRepaid(uint256 totalAmount, uint256 platformFee);
    event PrincipalRepaid(uint256 principal);
    event BondsRedeemed(address indexed investor, uint256 bonds, uint256 payment);
    event EarlyBuybackOpened(uint256 totalFunds, uint256 ratePerBond);
    event EarlyBuybackRedeemed(address indexed investor, uint256 bonds, uint256 payment);
    event MaturityReached();
    event EmergencyRedemptionProposed(uint256 rate, uint256 executableAt);
    event EmergencyRedemptionExecuted(uint256 rate);
    event EmergencyRedemptionCancelled(uint256 rate);
    event EarlyBuybackPoolWithdrawn(uint256 amount);
    event StateChanged(CorporateBond.State indexed oldState, CorporateBond.State indexed newState);
    event UpgradeProposed(address indexed implementation, uint256 executableAt);
    event UpgradeCancelled(address indexed implementation);
    event IdentityRecoveryFallback(address indexed wallet, string action);
    event AgentMintCapWindow(uint256 windowStart, uint256 mintedInWindow, uint256 cap);

    modifier onlyState(CorporateBond.State _state) {
        require(state == _state, "Bond: invalid state");
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function decimals() public pure override returns (uint8) { return 0; }
    function name() public view override returns (string memory) { return _tokenName; }
    function symbol() public view override returns (string memory) { return _tokenSymbol; }
}

/**
 * @title CorporateBond
 * @notice Token ERC-20 representant une obligation corporate tokenisee.
 *
 *  --- Audit H1 fixes (mai 2026) ---------------------------------------------
 *    S-01  repayPrincipal() paie automatiquement le coupon-stub final.
 *    S-02  mint() AGENT plafonne a 1% de totalIssuance par fenetre 24h.
 *    S-03  setEmergencyRedemptionRate -> propose/execute timelock 7 jours.
 *    S-04  UPGRADE_DELAY 48h -> 7 jours.
 *    S-05  Bond ne se binde plus lui-meme (factory s'en charge).
 *  --- H1 hotfix (Remix compile) ---------------------------------------------
 *    - Supprime __UUPSUpgradeable_init() (retire en OpenZeppelin v5).
 *    - Split initialize() en _validateInitArgs / _grantInitRoles / _initStorage
 *      pour rester sous la limite de 16 slots EVM SANS viaIR.
 *  --------------------------------------------------------------------------
 */
contract CorporateBond is BondStorage, UUPSUpgradeable, IERC3643 {


    // -------------------------------------------------------------------------
    //  Types
    // -------------------------------------------------------------------------

    enum State { SUBSCRIPTION, ACTIVE, MATURED, CLOSED, FAILED }

    enum PaymentMode { COUPON, BULLET }

    struct BondTerms {
        uint256 faceValue;
        uint256 totalIssuance;
        uint256 softCap;
        uint256 issuancePrice;
        uint256 minInvestment;
        uint256 couponRate;
        uint256 maturityDate;
        uint256 couponFrequency;
        PaymentMode paymentMode;
        bool earlyBuybackEnabled;
        uint256 subscriptionEnd;
        address paymentToken;
        address issuer;
    }

    // Keep infrequent setup and governance code outside the EIP-170 runtime
    // budget. The target is created with the implementation, never set by a
    // caller. Only the explicit entry points below forward their own calldata.
    BondConfiguration private immutable _configuration = new BondConfiguration();

    function _configure() private {
        Address.functionDelegateCall(address(_configuration), msg.data);
    }

    function initialize(
        string calldata, string calldata, BondTerms calldata,
        uint256, uint256, address, address, address
    ) external {
        _configure();
    }

    function _spendAllowance(address owner, address spender, uint256 value) internal override {
        require(!_frozen[spender] && _identityRegistry.isVerified(spender)
            && _tokenCompliance.canTransfer(spender, spender, 0));
        super._spendAllowance(owner, spender, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        // Failed pre-issuance has no economic rights. Only cancellation is allowed.
        if (state == State.FAILED && to != address(0)) revert FailedIssue();
        // The marketplace itself pulls a listing and releases it by order ID.
        if (_protected(to)) {
            if (msg.sender != to || from == address(0) || _forcedTransferInProgress) revert ProtectedEscrow();
            _custodian[to] = true;
        }
        if (_protected(from) && msg.sender != from && msg.sender != address(this)) revert ProtectedEscrow();
        if (!_forcedTransferInProgress) {
            if (from != address(0) && to != address(0)) {
                require(!paused(), "Pausable: paused");
                require(!_frozen[from] && !_frozen[to], "Bond: wallet frozen");
                require(value <= balanceOf(from) - _frozenTokens[from], "Bond: insufficient free balance");
                require(_identityRegistry.isVerified(from), "Bond: sender not compliant");
                require(_identityRegistry.isVerified(to), "Bond: recipient not compliant");
                require(_tokenCompliance.canTransfer(from, to, value), "Bond: compliance failure");
            } else if (from == address(0) && to != address(0)) {
                require(_identityRegistry.isVerified(to), "Bond: recipient not compliant");
                require(_tokenCompliance.canTransfer(address(0), to, value), "Bond: compliance failure");
            }
        } else if (to != address(0)) {
            require(_identityRegistry.isVerified(to), "Bond: recipient not compliant");
        }

        // Crystallize coupons before every balance change, even after maturity.
        if (totalCouponPerToken != 0) {
            if (from != address(0)) _accrueCoupon(from);
            if (to   != address(0)) _accrueCoupon(to);
        }

        // Preserve the record date even if the issuer funds the final coupon late.
        if (value != 0 && block.timestamp >= terms.maturityDate && redemptionRate == 0
            && terms.paymentMode == PaymentMode.COUPON) {
            if (from != address(0) && to != address(0) && from != to) {
                _record(from);
                _record(to);
            } else if (from == address(0) && _recordDate[to] != 0) {
                // Allocation reserved at issue but claimed after the record date.
                _recordDate[to] += value;
            }
        }
        super._update(from, to, value);

        if (from == address(0) && to != address(0)) {
            _tokenCompliance.created(to, value);
        } else if (from != address(0) && to == address(0)) {
            _tokenCompliance.destroyed(from, value);
        } else if (from != address(0) && to != address(0)) {
            _tokenCompliance.transferred(from, to, value);
        }
    }

    // ------- SUBSCRIPTION ----------------------------------------------------

    function subscribe(uint256) external { _configure(); }

    function cancelSubscription() external { _configure(); }

    // ------- ACTIVATION ------------------------------------------------------

    function activateBond()
        external
        nonReentrant
        onlyRole(ADMIN_ROLE)
        onlyState(State.SUBSCRIPTION)
    {
        require(
            block.timestamp >= terms.subscriptionEnd || totalSubscribed + totalSupply() == terms.totalIssuance,
            "Bond: subscription still open"
        );
        require(totalSubscribed >= terms.softCap, "Bond: soft cap not reached");

        uint256 raised   = totalPaymentReceived;
        uint256 setupFee = (raised * setupFeeBps) / BPS_DENOMINATOR;
        uint256 proceeds = raised - setupFee;

        if (setupFee > 0) {
            _payExact(address(this), address(feeCollector), setupFee);
            feeCollector.notifyFeeReceived(terms.paymentToken, setupFee, BondaryFeeCollector.FeeType.SETUP);
        }
        _payExact(address(this), terms.issuer, proceeds);

        issueDate            = terms.subscriptionEnd;
        nextCouponDate       = issueDate + terms.couponFrequency;
        couponEligibleSupply = totalSubscribed + totalSupply();
        require(couponEligibleSupply <= terms.totalIssuance, "Bond: overissued");

        _changeState(State.ACTIVE);
        emit BondActivated(totalSubscribed, raised, setupFee);
    }

    function failBond()
        external
        onlyRole(ADMIN_ROLE)
        onlyState(State.SUBSCRIPTION)
    {
        require(block.timestamp >= terms.subscriptionEnd, "Bond: subscription still open");
        require(totalSubscribed < terms.softCap,          "Bond: soft cap reached");
        _changeState(State.FAILED);
        emit BondFailed();
    }

    function claimAllocation() external nonReentrant {
        require(state == State.ACTIVE || state == State.MATURED, "Bond: invalid state");
        uint256 bonds = subscriptions[msg.sender];
        require(bonds > 0,                         "Bond: no allocation");
        require(!allocationClaimed[msg.sender],    "Bond: already claimed");

        allocationClaimed[msg.sender] = true;
        _mint(msg.sender, bonds);

        // _mint checkpoints any existing holdings. Only the reserved allocation
        // is entitled to retroactive coupons from the issue date.
        if (totalCouponPerToken != 0) _creditCoupon(msg.sender, bonds * totalCouponPerToken);
        emit AllocationClaimed(msg.sender, bonds);
    }

    function claimRefund() external { _configure(); }

    // ------- COUPONS ---------------------------------------------------------

    function payCoupon() external nonReentrant onlyState(State.ACTIVE) {
        require(terms.paymentMode == PaymentMode.COUPON, "Bond: not coupon mode");
        require(hasRole(ISSUER_ROLE, msg.sender), "Bond: not issuer");
        require(block.timestamp >= nextCouponDate && nextCouponDate <= terms.maturityDate, "Bond: coupon not due");
        require(couponEligibleSupply > 0,          "Bond: no bonds in circulation");

        uint256 couponAmount = expectedCouponAmount();
        require(couponAmount > 0, "Bond: zero coupon");

        uint256 platformFee = _fundCoupon(couponAmount);
        nextCouponDate += terms.couponFrequency;
        emit CouponPaid(couponsPaid, couponAmount, platformFee);
    }

    function _fundCoupon(uint256 couponAmount) private returns (uint256 platformFee) {
        platformFee = (couponAmount * platformCouponFeeBps) / BPS_DENOMINATOR;
        uint256 netCoupon   = couponAmount - platformFee;

        _payExact(msg.sender, address(this), netCoupon);
        if (platformFee > 0) {
            _payExact(msg.sender, address(feeCollector), platformFee);
            feeCollector.notifyFeeReceived(terms.paymentToken, platformFee, BondaryFeeCollector.FeeType.COUPON);
        }
        if (_trackFractions) unallocatedCouponUnits += netCoupon;
        totalCouponPerToken += (netCoupon * PRECISION) / couponEligibleSupply;
        couponsPaid++;
    }

    function settleCouponRounding(uint256) external { _configure(); }

    function claimCoupons() external { _configure(); }
    function distributeEscrow(address, uint256, uint256) external { _configure(); }
    function fundRecovery(uint256) external { _configure(); }
    function claimRecovery() external { _configure(); }

    // ------- MATURED ---------------------------------------------------------

    function signalMaturity() external onlyState(State.ACTIVE) {
        require(block.timestamp >= terms.maturityDate, "Bond: not matured");
        _changeState(State.MATURED);
        emit MaturityReached();
    }

    function repayBullet() external nonReentrant onlyRole(ISSUER_ROLE) {
        require(terms.paymentMode == PaymentMode.BULLET, "Bond: not bullet mode");
        require(state == State.ACTIVE || state == State.MATURED, "Bond: invalid state");
        require(block.timestamp >= terms.maturityDate, "Bond: not matured");
        require(couponEligibleSupply > 0, "Bond: no bonds");
        require(redemptionRate == 0, "Bond: already repaid");

        uint256 principal     = couponEligibleSupply * terms.faceValue;
        uint256 totalInterest = _interest(terms.maturityDate - issueDate);
        uint256 platformFee   = (totalInterest * platformCouponFeeBps) / BPS_DENOMINATOR;
        uint256 netInterest   = totalInterest - platformFee;
        uint256 totalNet      = principal + netInterest;

        _payExact(msg.sender, address(this), totalNet);
        if (platformFee > 0) {
            _payExact(msg.sender, address(feeCollector), platformFee);
            feeCollector.notifyFeeReceived(terms.paymentToken, platformFee, BondaryFeeCollector.FeeType.REDEMPTION);
        }
        // Bullet interest shares the existing fraction ledger. Never add
        // principal, buyback funds or emergency provisions to this reserve.
        if (_trackFractions) unallocatedCouponUnits += netInterest;
        redemptionRate = (totalNet * PRECISION) / couponEligibleSupply;
        if (state == State.ACTIVE) _changeState(State.MATURED);
        emit BulletRepaid(totalNet + platformFee, platformFee);
    }

    function repayPrincipal() external nonReentrant onlyRole(ISSUER_ROLE) {
        require(terms.paymentMode == PaymentMode.COUPON, "Bond: not coupon mode");
        require(state == State.ACTIVE || state == State.MATURED, "Bond: invalid state");
        require(block.timestamp >= terms.maturityDate, "Bond: not matured");
        require(couponEligibleSupply > 0, "Bond: no bonds");
        require(redemptionRate == 0, "Bond: already repaid");

        if (!finalCouponPaid) {
            _payFinalStubCoupon();
            finalCouponPaid = true;
        }

        uint256 principal = couponEligibleSupply * terms.faceValue;
        _payExact(msg.sender, address(this), principal);
        redemptionRate = (principal * PRECISION) / couponEligibleSupply;
        if (state == State.ACTIVE) _changeState(State.MATURED);
        emit PrincipalRepaid(principal);
    }

    /// @dev S-01 stub coupon, extracted to keep `repayPrincipal` stack shallow.
    function _payFinalStubCoupon() private {
        uint256 stubPeriod = _finalCouponPeriod();
        uint256 stubGross = _interest(stubPeriod);
        if (stubGross == 0) return;
        uint256 stubFee = _fundCoupon(stubGross);
        emit FinalCouponPaid(couponsPaid, stubPeriod, stubGross, stubFee);
    }

    // ------- REDEEM ----------------------------------------------------------

    function redeemBonds(uint256 bondAmount) external nonReentrant onlyState(State.MATURED) {
        require(bondAmount > 0,                         "Bond: zero amount");
        require(balanceOf(msg.sender) >= bondAmount,    "Bond: insufficient bonds");
        require(redemptionRate > 0,                     "Bond: principal not deposited");

        uint256 scaled = bondAmount * redemptionRate;
        uint256 payout = scaled / PRECISION;
        if (terms.paymentMode == PaymentMode.BULLET && unallocatedCouponUnits != 0) {
            payout = bondAmount * terms.faceValue;
            _creditCoupon(msg.sender, scaled - payout * PRECISION);
        }
        _burnBondTokens(msg.sender, bondAmount);
        if (defaultSupply != 0) redeemedInDefault[msg.sender] += bondAmount;
        payout += _pendingCoupons[msg.sender];
        _pendingCoupons[msg.sender] = 0;
        _payExact(address(this), msg.sender, payout);
        emit BondsRedeemed(msg.sender, bondAmount, payout);
        if (couponEligibleSupply == 0) {
            _changeState(State.CLOSED);
        }
    }

    function proposeEmergencyRedemptionRate(uint256) external { _configure(); }
    function executeEmergencyRedemptionRate() external { _configure(); }
    function cancelEmergencyRedemptionRate() external { _configure(); }

    // ------- EARLY BUYBACK ---------------------------------------------------

    function openEarlyBuyback(uint256, uint256) external { _configure(); }

    function redeemEarly(uint256 bondAmount) external nonReentrant onlyState(State.ACTIVE) {
        require(block.timestamp < terms.maturityDate, "Bond: already matured");
        require(earlyBuybackPool > 0,                "Bond: no buyback pool");
        require(bondAmount > 0,                      "Bond: zero amount");
        require(balanceOf(msg.sender) >= bondAmount, "Bond: insufficient bonds");

        uint256 payout = (bondAmount * earlyBuybackRate) / PRECISION;
        require(payout <= earlyBuybackPool,          "Bond: pool exhausted");

        earlyBuybackPool -= payout;
        _burnBondTokens(msg.sender, bondAmount);
        _payExact(address(this), msg.sender, payout);
        emit EarlyBuybackRedeemed(msg.sender, bondAmount, payout);
        // Includes unclaimed allocations, unlike totalSupply().
        if (couponEligibleSupply == 0) _changeState(State.CLOSED);
    }

    function withdrawEarlyBuybackPool() external { _configure(); }

    // ------- VIEWS -----------------------------------------------------------

    function _interest(uint256 duration) private view returns (uint256) {
        return (couponEligibleSupply * terms.faceValue * terms.couponRate * duration)
            / (BPS_DENOMINATOR * YEAR_IN_SECONDS);
    }

    function expectedCouponAmount() public view returns (uint256) {
        return _interest(terms.couponFrequency);
    }

    function expectedBulletRepayment() public view returns (uint256) {
        if (issueDate == 0) return 0;
        return couponEligibleSupply * terms.faceValue + _interest(terms.maturityDate - issueDate);
    }

    function _finalCouponPeriod() private view returns (uint256) {
        uint256 lastCouponDate = couponsPaid == 0 ? issueDate : nextCouponDate - terms.couponFrequency;
        return terms.maturityDate > lastCouponDate ? terms.maturityDate - lastCouponDate : 0;
    }

    function expectedFinalCouponAmount() external view returns (uint256) {
        if (terms.paymentMode != PaymentMode.COUPON || finalCouponPaid || block.timestamp < terms.maturityDate) return 0;
        return _interest(_finalCouponPeriod());
    }

    function pendingCoupons(address account) external view returns (uint256) {
        uint256 scaled = _weight(account) * (totalCouponPerToken - _couponCheckpoint[account]);
        return _pendingCoupons[account] + (scaled + _couponRemainder[account]) / PRECISION;
    }

    function getTerms() external view returns (BondTerms memory) { return terms; }
    function totalRaised() external view returns (uint256) { return totalPaymentReceived; }

    function remainingAgentMintCap() external view returns (uint256) {
        uint256 headroom = terms.totalIssuance - couponEligibleSupply;
        if (state == State.SUBSCRIPTION) return headroom - totalSubscribed;
        if (state != State.ACTIVE || block.timestamp >= terms.maturityDate) return 0;
        uint256 cap = (terms.totalIssuance * AGENT_MINT_CAP_BPS) / BPS_DENOMINATOR;
        if (block.timestamp < _agentMintWindowStart + 1 days) cap -= _agentMintInWindow;
        return headroom < cap ? headroom : cap;
    }

    // ------- ERC-3643 token API ----------------------------------------------

    function version() external pure override returns (string memory) { return TOKEN_VERSION; }
    function onchainID() external view override returns (address) { return _tokenOnchainID; }
    function identityRegistry() external view override returns (IIdentityRegistry) { return _identityRegistry; }
    function compliance() external view override returns (ICompliance) { return _tokenCompliance; }
    function isFrozen(address userAddress) external view override returns (bool) { return _frozen[userAddress]; }
    function getFrozenTokens(address userAddress) external view override returns (uint256) { return _frozenTokens[userAddress]; }

    function setName(string calldata) external override { _configure(); }
    function setSymbol(string calldata) external override { _configure(); }
    function setOnchainID(address) external override { _configure(); }
    function setIdentityRegistry(address) external override { _configure(); }
    function setCompliance(address) external override { _configure(); }

    function setAddressFrozen(address, bool) external override { _configure(); }
    function freezePartialTokens(address, uint256) external override { _configure(); }
    function unfreezePartialTokens(address, uint256) external override { _configure(); }

    function forcedTransfer(address from, address to, uint256 amount)
        public
        override
        onlyRole(AGENT_ROLE)
        returns (bool)
    {
        _forceTransferTokens(from, to, amount);
        return true;
    }

    function mint(address to, uint256 amount) public override onlyRole(AGENT_ROLE) {
        require(
            state == State.SUBSCRIPTION || state == State.ACTIVE,
            "Bond: mint only allowed during subscription or active"
        );
        if (state == State.ACTIVE) {
            require(block.timestamp < terms.maturityDate, "Bond: already matured");
            if (block.timestamp >= _agentMintWindowStart + 1 days) {
                _agentMintWindowStart = block.timestamp;
                _agentMintInWindow = 0;
            }
            uint256 cap = (terms.totalIssuance * AGENT_MINT_CAP_BPS) / BPS_DENOMINATOR;
            require(_agentMintInWindow + amount <= cap, "Bond: agent mint cap exceeded");
            _agentMintInWindow += amount;
            emit AgentMintCapWindow(_agentMintWindowStart, _agentMintInWindow, cap);
        }
        // Subscriptions are reserved even before holders claim their tokens.
        uint256 reserved = state == State.SUBSCRIPTION ? totalSubscribed : 0;
        require(couponEligibleSupply + reserved + amount <= terms.totalIssuance, "Bond: exceeds remaining capacity");
        couponEligibleSupply += amount;
        _mint(to, amount);
    }

    function burn(address userAddress, uint256 amount) public override onlyRole(AGENT_ROLE) {
        require(redemptionRate == 0, "Bond: already repaid");
        require(state == State.FAILED || block.timestamp < terms.maturityDate, "Bond: already matured");
        _agentBurnBondTokens(userAddress, amount);
        if (state == State.ACTIVE && couponEligibleSupply == 0) _changeState(State.CLOSED);
    }

    /// Unblock proxies upgraded after an agent already burned the last unit.
    function closeEmptyIssue() external {
        require(state == State.ACTIVE || state == State.MATURED);
        require(couponEligibleSupply == 0 && totalSupply() == 0);
        _changeState(State.CLOSED);
    }

    function recoverLegacyEscrow(address, address) external { _configure(); }

    // Only the fixed configuration module can call back through the proxy.
    function releaseLegacy(address market, address recipient) external {
        if (msg.sender != address(this)) revert ProtectedEscrow();
        _moveTokensOnRecovery(market, recipient);
    }

    function recoveryAddress(address lostWallet, address newWallet, address investorOnchainID)
        external
        override
        onlyRole(AGENT_ROLE)
        nonReentrant
        returns (bool)
    {
        require(address(_identityRegistry) == address(_tokenCompliance));
        IRecoveryRegistry(address(_identityRegistry)).recoverSingle(lostWallet, newWallet, investorOnchainID);
        require(_recover(lostWallet, newWallet, investorOnchainID));
        return true;
    }

    // Only the shared registry can coordinate and the operator must also
    // hold the agent role on every issue whose rights are being migrated.
    function recoverShared(address operator, address lost, address destination, address identity)
        external nonReentrant returns (bool)
    {
        require(msg.sender == address(_identityRegistry) && msg.sender == address(_tokenCompliance));
        if (!_recover(lost, destination, identity)) return false;
        _checkRole(AGENT_ROLE, operator);
        return true;
    }

    function _recover(address lostWallet, address newWallet, address investorOnchainID) private returns (bool) {
        if (_protected(lostWallet) || _protected(newWallet)) revert ProtectedEscrow();
        bool allocation = !allocationClaimed[lostWallet] && subscriptions[lostWallet] != 0;
        if (!(allocation || balanceOf(lostWallet) != 0 || redeemedInDefault[lostWallet] != 0
            || _pendingCoupons[lostWallet] != 0
            || _couponRemainder[lostWallet] != 0
            || (_recordDate[lostWallet] > 1 && (redemptionRate == 0 || _couponCheckpoint[lostWallet] < totalCouponPerToken)))) return false;
        require(!_identityRegistry.isVerified(lostWallet) && _identityRegistry.isVerified(newWallet));

        if (allocation) {
            // Claimed subscriptions are history, never a second mint entitlement.
            if (allocationClaimed[newWallet]) {
                delete subscriptions[newWallet];
                delete paymentDeposited[newWallet];
                delete allocationClaimed[newWallet];
            }
            subscriptions[newWallet] += subscriptions[lostWallet];
            paymentDeposited[newWallet] += paymentDeposited[lostWallet];
            delete subscriptions[lostWallet];
            delete paymentDeposited[lostWallet];
        }
        _moveTokensOnRecovery(lostWallet, newWallet);

        emit RecoverySuccess(lostWallet, newWallet, investorOnchainID);
        return true;
    }

    /// @dev Extracted from `recoveryAddress` to keep the stack within EVM's
    ///      16-slot limit when compiling without viaIR.
    function _moveTokensOnRecovery(address lostWallet, address newWallet) private {
        uint256 recoveredBalance = balanceOf(lostWallet);
        uint256 frozenAmount = _frozenTokens[lostWallet];
        bool wasFrozen = _frozen[lostWallet];

        if (state == State.FAILED && recoveredBalance != 0) {
            _agentBurnBondTokens(lostWallet, recoveredBalance);
            return;
        }
        if (recoveredBalance > 0) {
            _forceTransferTokens(lostWallet, newWallet, recoveredBalance);
        } else {
            // A redeemed default claim can outlive its tokens. Never mutate
            // the fraction ranking while the settlement heap is being built.
            require(state != State.CLOSED || _cursor == 0 || unallocatedCouponUnits == 0, "Bond: settle coupons first");
            _accrueCoupon(lostWallet);
            _accrueCoupon(newWallet);
        }

        // The transfer crystallized old coupons. Move those rights before the
        // old identity is removed, including fractions of a payment unit.
        if (_recordDate[lostWallet] != 0 && redemptionRate == 0) {
            _record(newWallet);
            _recordDate[newWallet] += _recordDate[lostWallet] - 1;
            _recordDate[lostWallet] = 1;
        }
        redeemedInDefault[newWallet] += redeemedInDefault[lostWallet];
        recoveryPaid[newWallet] += recoveryPaid[lostWallet];
        delete redeemedInDefault[lostWallet];
        delete recoveryPaid[lostWallet];
        _pendingCoupons[newWallet] += _pendingCoupons[lostWallet];
        delete _pendingCoupons[lostWallet];
        // Merge unsettled fractions even after the last burn. Once final awards
        // are paid out, fractions are historical and must never be credited again.
        if (state != State.CLOSED || unallocatedCouponUnits != 0)
            _creditCoupon(newWallet, _couponRemainder[lostWallet]);
        delete _couponRemainder[lostWallet];

        if (frozenAmount > 0) {
            _freezePartialTokens(newWallet, frozenAmount);
        }
        if (wasFrozen) {
            _frozen[newWallet] = true;
            emit IERC3643.AddressFrozen(newWallet, true, msg.sender);
        }
    }

    function batchTransfer(address[] calldata toList, uint256[] calldata amounts) external override {
        uint256 len = toList.length;
        require(len == amounts.length, "Bond: length mismatch");
        require(len <= MAX_BATCH_SIZE,  "Bond: batch too large");
        for (uint256 i = 0; i < len;) {
            transfer(toList[i], amounts[i]);
            unchecked { ++i; }
        }
    }

    function batchForcedTransfer(
        address[] calldata fromList,
        address[] calldata toList,
        uint256[] calldata amounts
    ) external override {
        uint256 len = fromList.length;
        require(len == toList.length && len == amounts.length, "Bond: length mismatch");
        require(len <= MAX_BATCH_SIZE, "Bond: batch too large");
        for (uint256 i = 0; i < len;) {
            forcedTransfer(fromList[i], toList[i], amounts[i]);
            unchecked { ++i; }
        }
    }

    function batchMint(address[] calldata toList, uint256[] calldata amounts) external override {
        require(toList.length == amounts.length, "Bond: length mismatch");
        require(toList.length <= MAX_BATCH_SIZE,  "Bond: batch too large");
        for (uint256 i = 0; i < toList.length; i++) {
            mint(toList[i], amounts[i]);
        }
    }

    function batchBurn(address[] calldata userAddresses, uint256[] calldata amounts) external override {
        require(userAddresses.length == amounts.length, "Bond: length mismatch");
        require(userAddresses.length <= MAX_BATCH_SIZE, "Bond: batch too large");
        for (uint256 i = 0; i < userAddresses.length; i++) {
            burn(userAddresses[i], amounts[i]);
        }
    }

    function batchSetAddressFrozen(address[] calldata, bool[] calldata) external override { _configure(); }
    function batchFreezePartialTokens(address[] calldata, uint256[] calldata) external override { _configure(); }
    function batchUnfreezePartialTokens(address[] calldata, uint256[] calldata) external override { _configure(); }

    // ------- PAUSE + UPGRADE TIMELOCK ----------------------------------------

    function pause() external override onlyRole(AGENT_ROLE) { _pause(); }
    function unpause() external override onlyRole(AGENT_ROLE) { _unpause(); }

    function proposeUpgrade(address) external { _configure(); }
    function cancelUpgrade() external { _configure(); }

    function _forceTransferTokens(address from, address to, uint256 amount) internal {
        require(balanceOf(from) >= amount, "Bond: insufficient bonds");
        uint256 freeBalance = balanceOf(from) - _frozenTokens[from];
        if (amount > freeBalance) {
            uint256 tokensToUnfreeze = amount - freeBalance;
            _frozenTokens[from] -= tokensToUnfreeze;
            emit IERC3643.TokensUnfrozen(from, tokensToUnfreeze);
        }
        _forcedTransferInProgress = true;
        _transfer(from, to, amount);
        _forcedTransferInProgress = false;
    }

    function _burnBondTokens(address userAddress, uint256 amount) internal {
        require(balanceOf(userAddress) >= amount, "Bond: insufficient bonds");
        require(_identityRegistry.isVerified(userAddress), "Bond: holder not compliant");
        require(!_frozen[userAddress], "Bond: wallet frozen");
        require(amount <= balanceOf(userAddress) - _frozenTokens[userAddress], "Bond: insufficient free balance");
        couponEligibleSupply -= amount;
        _burn(userAddress, amount);
    }

    function _agentBurnBondTokens(address userAddress, uint256 amount) internal {
        require(balanceOf(userAddress) >= amount, "Bond: insufficient bonds");
        uint256 freeBalance = balanceOf(userAddress) - _frozenTokens[userAddress];
        if (amount > freeBalance) {
            uint256 tokensToUnfreeze = amount - freeBalance;
            _frozenTokens[userAddress] -= tokensToUnfreeze;
            emit IERC3643.TokensUnfrozen(userAddress, tokensToUnfreeze);
        }
        couponEligibleSupply -= amount;
        _burn(userAddress, amount);
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(newImplementation == pendingUpgradeImpl, "Bond: upgrade not proposed");
        require(block.timestamp >= pendingUpgradeTimestamp, "Bond: upgrade timelocked");
        pendingUpgradeImpl = address(0);
        pendingUpgradeTimestamp = 0;
    }

    function _changeState(State newState) internal {
        emit StateChanged(state, newState);
        state = newState;
    }
}

/// @dev Executes in proxy storage. The inherited constructor disables direct
/// initialization. Authorization and initializer checks run here with the
/// original caller, before any changes to the proxy.
contract BondConfiguration is BondStorage {
    event LegacyScan(address indexed market, uint256 cursor, uint256 total);
    event LegacyCouponsReleased(address indexed market, address indexed recipient, uint256 amount);
    event LegacyReleased(address indexed market, address indexed recipient, uint256 amount);

    /// For an upgraded bond only. Pause the market after resolving its orders.
    /// Closed IDs are immutable and never reused, so scans can resume safely.
    function recoverLegacyEscrow(address market, address recipient)
        external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant
    {
        ILegacyEscrow book = ILegacyEscrow(market);
        if (!_protected(market) || !book.paused() || _protected(recipient)
            || !_identityRegistry.isVerified(recipient) || _frozen[recipient]
            || _frozen[market] || _frozenTokens[market] != 0) revert ProtectedEscrow();
        uint256 cursor = _clearedOrders[market];
        uint256 total = book.nextOrderId();
        uint256 end = cursor + 64;
        while (cursor < total && cursor < end) {
            (address issue,,,,,,bool active) = book.orders(cursor);
            if (active && issue == address(this)) revert ProtectedEscrow();
            ++cursor;
        }
        _clearedOrders[market] = cursor;
        emit LegacyScan(market, cursor, total);
        if (cursor != total) return;
        uint256 amount = balanceOf(market);
        if (amount == 0) {
            // Only already crystallized whole units. No transfer of principal,
            // record-date balances, default claims or fractional rankings.
            uint256 coupons = _pendingCoupons[market];
            if (coupons == 0) revert ProtectedEscrow();
            delete _pendingCoupons[market];
            _pendingCoupons[recipient] += coupons;
            emit LegacyCouponsReleased(market, recipient, coupons);
            return;
        }
        CorporateBond(address(this)).releaseLegacy(market, recipient);
        emit LegacyReleased(market, recipient, amount);
    }

    function setAddressFrozen(address userAddress, bool freeze) public onlyRole(AGENT_ROLE) {
        if (freeze && _protected(userAddress)) revert ProtectedEscrow();
        _frozen[userAddress] = freeze;
        emit IERC3643.AddressFrozen(userAddress, freeze, msg.sender);
    }

    function freezePartialTokens(address userAddress, uint256 amount) public onlyRole(AGENT_ROLE) {
        _freezePartialTokens(userAddress, amount);
    }

    function unfreezePartialTokens(address userAddress, uint256 amount) public onlyRole(AGENT_ROLE) {
        _unfreezePartialTokens(userAddress, amount);
    }

    function batchSetAddressFrozen(address[] calldata userAddresses, bool[] calldata freeze) external {
        require(userAddresses.length == freeze.length, "Bond: length mismatch");
        require(userAddresses.length <= MAX_BATCH_SIZE, "Bond: batch too large");
        for (uint256 i = 0; i < userAddresses.length; i++) {
            setAddressFrozen(userAddresses[i], freeze[i]);
        }
    }

    function batchFreezePartialTokens(address[] calldata userAddresses, uint256[] calldata amounts)
        external
    {
        require(userAddresses.length == amounts.length, "Bond: length mismatch");
        require(userAddresses.length <= MAX_BATCH_SIZE, "Bond: batch too large");
        for (uint256 i = 0; i < userAddresses.length; i++) {
            freezePartialTokens(userAddresses[i], amounts[i]);
        }
    }

    function batchUnfreezePartialTokens(address[] calldata userAddresses, uint256[] calldata amounts)
        external
    {
        require(userAddresses.length == amounts.length, "Bond: length mismatch");
        require(userAddresses.length <= MAX_BATCH_SIZE, "Bond: batch too large");
        for (uint256 i = 0; i < userAddresses.length; i++) {
            unfreezePartialTokens(userAddresses[i], amounts[i]);
        }
    }

    function _unfreezePartialTokens(address userAddress, uint256 amount) internal {
        require(_frozenTokens[userAddress] >= amount, "Bond: amount exceeds frozen");
        _frozenTokens[userAddress] -= amount;
        emit IERC3643.TokensUnfrozen(userAddress, amount);
    }




    function subscribe(uint256 bondAmount)
        external
        nonReentrant
        whenNotPaused
        onlyState(CorporateBond.State.SUBSCRIPTION)
    {
        require(block.timestamp < terms.subscriptionEnd, "Bond: subscription ended");
        require(_identityRegistry.isVerified(msg.sender), "Bond: not compliant");
        require(bondAmount > 0,                          "Bond: zero amount");

        uint256 remaining = terms.totalIssuance - totalSubscribed - totalSupply();
        require(remaining > 0, "Bond: fully subscribed");
        require(bondAmount <= remaining, "Bond: exceeds remaining capacity");

        uint256 payment = bondAmount * terms.issuancePrice;
        require(payment >= terms.minInvestment, "Bond: below min investment");

        subscriptions[msg.sender]    += bondAmount;
        paymentDeposited[msg.sender] += payment;
        totalSubscribed              += bondAmount;
        totalPaymentReceived         += payment;

        _payExact(msg.sender, address(this), payment);
        emit Subscribed(msg.sender, bondAmount, payment);
    }

    function _checkRefund() private view {
        require(!_frozen[msg.sender] && _identityRegistry.isVerified(msg.sender)
            && _tokenCompliance.canTransfer(address(0), msg.sender, 0), "Bond: holder restricted");
    }

    function cancelSubscription() external nonReentrant onlyState(CorporateBond.State.SUBSCRIPTION) {
        uint256 bonds   = subscriptions[msg.sender];
        uint256 payment = paymentDeposited[msg.sender];
        require(bonds > 0, "Bond: no subscription");
        _checkRefund();

        subscriptions[msg.sender]    = 0;
        paymentDeposited[msg.sender] = 0;
        totalSubscribed              -= bonds;
        totalPaymentReceived         -= payment;

        _payExact(address(this), msg.sender, payment);
        emit SubscriptionCancelled(msg.sender, bonds, payment);
    }

    function claimRefund() external nonReentrant onlyState(CorporateBond.State.FAILED) {
        uint256 payment = paymentDeposited[msg.sender];
        require(payment > 0, "Bond: no payment");
        _checkRefund();
        paymentDeposited[msg.sender] = 0;
        subscriptions[msg.sender]    = 0;
        _payExact(address(this), msg.sender, payment);
        emit RefundClaimed(msg.sender, payment);
    }

    function proposeUpgrade(address newImplementation) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(pendingUpgradeImpl == address(0), "Bond: upgrade already pending");
        require(newImplementation != address(0), "Bond: zero implementation");
        require(newImplementation.code.length > 0, "Bond: implementation not contract");
        pendingUpgradeImpl = newImplementation;
        pendingUpgradeTimestamp = block.timestamp + UPGRADE_DELAY;
        emit UpgradeProposed(newImplementation, pendingUpgradeTimestamp);
    }

    function cancelUpgrade() external onlyRole(DEFAULT_ADMIN_ROLE) {
        address oldPending = pendingUpgradeImpl;
        require(oldPending != address(0), "Bond: no upgrade pending");
        pendingUpgradeImpl = address(0);
        pendingUpgradeTimestamp = 0;
        emit UpgradeCancelled(oldPending);
    }

    function openEarlyBuyback(uint256 totalFunds, uint256 ratePerBond)
        external
        nonReentrant
        onlyRole(ISSUER_ROLE)
        onlyState(CorporateBond.State.ACTIVE)
    {
        require(terms.earlyBuybackEnabled,  "Bond: buyback not enabled");
        require(totalFunds > 0,             "Bond: zero funds");
        require(ratePerBond > 0,            "Bond: zero rate");
        require(ratePerBond <= type(uint256).max / PRECISION, "Bond: rate too high");
        require(block.timestamp < terms.maturityDate, "Bond: already matured");

        _payExact(msg.sender, address(this), totalFunds);
        if (earlyBuybackPool > 0) {
            require(
                ratePerBond * PRECISION == earlyBuybackRate,
                "Bond: cannot change rate while pool active"
            );
        }
        earlyBuybackPool += totalFunds;
        earlyBuybackRate  = ratePerBond * PRECISION;
        emit EarlyBuybackOpened(totalFunds, ratePerBond);
    }

    function withdrawEarlyBuybackPool() external nonReentrant onlyRole(ISSUER_ROLE) {
        require(
            state == CorporateBond.State.MATURED || state == CorporateBond.State.CLOSED || state == CorporateBond.State.FAILED,
            "Bond: buyback pool still active"
        );
        uint256 remaining = earlyBuybackPool;
        require(remaining > 0, "Bond: empty buyback pool");
        earlyBuybackPool = 0;
        _payExact(address(this), terms.issuer, remaining);
        emit EarlyBuybackPoolWithdrawn(remaining);
    }

    function claimCoupons() external nonReentrant {
        require(terms.paymentMode == CorporateBond.PaymentMode.COUPON || state == CorporateBond.State.CLOSED, "Bond: not coupon mode");
        require(_identityRegistry.isVerified(msg.sender), "Bond: holder not compliant");
        require(!_frozen[msg.sender], "Bond: wallet frozen");
        _accrueCoupon(msg.sender);
        uint256 amount = _pendingCoupons[msg.sender];
        require(amount > 0, "Bond: nothing to claim");
        _pendingCoupons[msg.sender] = 0;
        _payExact(address(this), msg.sender, amount);
        emit CouponsClaimed(msg.sender, amount);
    }

    /// Debit only the calling escrow's own indexed entitlement. Pay whole units
    /// immediately and merge fractions into the beneficiary's coupon account.
    function distributeEscrow(address recipient, uint256 scaled, uint256 released)
        external nonReentrant
    {
        require(feeCollector.hasRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), msg.sender), "Bond: not escrow");
        require(_identityRegistry.isVerified(recipient) && !_frozen[recipient], "Bond: invalid recipient");
        require(state != CorporateBond.State.CLOSED, "Bond: closed");
        _accrueCoupon(msg.sender);
        _accrueCoupon(recipient);
        if (released != 0 && _recordDate[msg.sender] != 0 && redemptionRate == 0) {
            require(_recordDate[msg.sender] > released, "Bond: invalid release");
            _record(recipient);
            _recordDate[msg.sender] -= released;
            _recordDate[recipient] += released;
        }
        uint256 whole = scaled / PRECISION;
        uint256 fraction = scaled % PRECISION;
        if (_couponRemainder[msg.sender] < fraction) {
            --_pendingCoupons[msg.sender];
            if (_trackFractions) ++unallocatedCouponUnits;
            _couponRemainder[msg.sender] += PRECISION;
        }
        _couponRemainder[msg.sender] -= fraction;
        _pendingCoupons[msg.sender] -= whole;
        if (fraction != 0) _creditCoupon(recipient, fraction);
        if (whole != 0) _payExact(address(this), recipient, whole);
    }

    function _provision(uint256 amount) private {
        _payExact(msg.sender, address(this), amount);
    }

    /// Payment-token base units per original bond. Allow later instalments
    /// even after all securities have been burned.
    function fundRecovery(uint256 perBond) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(defaultSupply != 0 && perBond != 0, "Bond: no recovery");
        uint256 cumulative = recoveredPerBond + perBond;
        require(cumulative <= terms.faceValue - redemptionRate / PRECISION, "Bond: exceeds principal");
        uint256 amount = defaultSupply * perBond;
        _provision(amount);
        recoveredPerBond = cumulative;
        emit RecoveryFunded(amount, cumulative);
    }

    function claimRecovery() external nonReentrant {
        require(_identityRegistry.isVerified(msg.sender) && !_frozen[msg.sender], "Bond: holder restricted");
        uint256 entitlement = redeemedInDefault[msg.sender] * recoveredPerBond;
        uint256 amount = entitlement - recoveryPaid[msg.sender];
        require(amount != 0, "Bond: nothing to recover");
        recoveryPaid[msg.sender] = entitlement;
        _payExact(address(this), msg.sender, amount);
        emit RecoveryClaimed(msg.sender, amount);
    }

    function _higher(address x, address y) private view returns (bool) {
        uint256 a = _couponRemainder[x];
        uint256 b = _couponRemainder[y];
        return a > b || (a == b && x < y);
    }

    /// After the final burn first credit whole units for record-date holders.
    /// Rank fractions once, then award one unit per winner via claimCoupons.
    function settleCouponRounding(uint256 steps) external onlyState(CorporateBond.State.CLOSED) {
        require(steps > 0 && steps <= 64, "Bond: invalid steps");
        for (uint256 i; i < steps && unallocatedCouponUnits != 0; ++i) {
            // Former holders may never redeem. Reserve their whole coupons first.
            if (_recordCursor < _recordAccounts.length) {
                _accrueCoupon(_recordAccounts[_recordCursor++]);
                continue;
            }
            if (_cursor < _participants.length) {
                address account = _participants[_cursor++];
                if (_couponRemainder[account] == 0) continue;
                uint256 pos = _heap.length;
                _heap.push(account);
                while (pos != 0) {
                    uint256 parent = (pos - 1) / 2;
                    if (!_higher(account, _heap[parent])) break;
                    _heap[pos] = _heap[parent];
                    pos = parent;
                }
                _heap[pos] = account;
            } else {
                if (_heap.length == 0) break;
                address winner = _heap[0];
                ++_pendingCoupons[winner];
                --unallocatedCouponUnits;
                emit CouponUnitAssigned(winner);
                address last = _heap[_heap.length - 1];
                _heap.pop();
                if (_heap.length == 0) break;
                uint256 pos;
                while (2 * pos + 1 < _heap.length) {
                    uint256 child = 2 * pos + 1;
                    if (child + 1 < _heap.length && _higher(_heap[child + 1], _heap[child])) ++child;
                    if (!_higher(_heap[child], last)) break;
                    _heap[pos] = _heap[child];
                    pos = child;
                }
                _heap[pos] = last;
            }
        }
    }

    function initialize(
        string  memory _name,
        string  memory _symbol,
        CorporateBond.BondTerms calldata _terms,
        uint256 _setupFeeBps,
        uint256 _platformCouponFeeBps,
        address _compliance,
        address _feeCollector,
        address admin
    ) external initializer {
        __ERC20_init(_name, _symbol);
        __AccessControl_init();
        __Pausable_init();
        __ReentrancyGuard_init();

        _validateInitArgs(_terms, _setupFeeBps, _platformCouponFeeBps, _feeCollector, admin);
        _grantInitRoles(_terms.issuer, admin);
        _trackFractions = true;
        _initStorage(_name, _symbol, _terms, _setupFeeBps, _platformCouponFeeBps, _feeCollector);

        _setIdentityRegistry(_compliance);
        _setComplianceInitial(_compliance);
        emit IERC3643.UpdatedTokenInformation(_tokenName, _tokenSymbol, decimals(), TOKEN_VERSION, _tokenOnchainID);
    }

    /// @dev Split out of `initialize` to keep the stack within the 16-slot
    ///      EVM limit when compiling without `viaIR` (e.g. default Remix).
    function _validateInitArgs(
        CorporateBond.BondTerms calldata _terms,
        uint256 _setupFeeBps,
        uint256 _platformCouponFeeBps,
        address _feeCollector,
        address admin
    ) private view {
        require(admin != address(0),                              "Bond: zero admin");
        require(_terms.totalIssuance > 0,                        "Bond: zero issuance");
        require(_terms.softCap <= _terms.totalIssuance,          "Bond: softCap > totalIssuance");
        require(_terms.issuancePrice > 0,                        "Bond: zero price");
        require(_terms.faceValue > 0,                            "Bond: zero faceValue");
        require(_terms.couponRate > 0,                           "Bond: zero rate");
        require(_terms.couponRate < BPS_DENOMINATOR,             "Bond: rate >= 100%");
        require(
            _terms.paymentMode == CorporateBond.PaymentMode.BULLET || _terms.couponFrequency >= 1 days,
            "Bond: couponFrequency must be >= 1 day for COUPON mode"
        );
        require(_terms.maturityDate > block.timestamp,           "Bond: maturity in past");
        require(_terms.subscriptionEnd > block.timestamp,        "Bond: subscriptionEnd in past");
        require(_terms.subscriptionEnd < _terms.maturityDate,    "Bond: end after maturity");
        require(_terms.paymentToken != address(0),               "Bond: zero payment token");
        require(_terms.paymentToken.code.length > 0,              "Bond: invalid payment token");
        require(_terms.issuer != address(0),                     "Bond: zero issuer");
        require(_feeCollector != address(0),                     "Bond: zero feeCollector");
        require(_feeCollector.code.length > 0,                    "Bond: invalid feeCollector");
        require(_setupFeeBps < BPS_DENOMINATOR,                  "Bond: setup fee >= 100%");
        require(_platformCouponFeeBps < BPS_DENOMINATOR,         "Bond: platform fee >= 100%");
    }

    function _grantInitRoles(address issuer_, address admin) private {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
        _grantRole(AGENT_ROLE, admin);
        _grantRole(ISSUER_ROLE, issuer_);
    }

    function _initStorage(
        string memory _name,
        string memory _symbol,
        CorporateBond.BondTerms calldata _terms,
        uint256 _setupFeeBps,
        uint256 _platformCouponFeeBps,
        address _feeCollector
    ) private {
        _tokenName           = _name;
        _tokenSymbol         = _symbol;
        terms                = _terms;
        setupFeeBps          = _setupFeeBps;
        platformCouponFeeBps = _platformCouponFeeBps;
        feeCollector         = BondaryFeeCollector(_feeCollector);
        state                = CorporateBond.State.SUBSCRIPTION;
    }

    // ------- S-03 : Emergency redemption rate avec timelock 7 jours ----------

    function proposeEmergencyRedemptionRate(uint256 rate)
        external
        onlyRole(ADMIN_ROLE)
        onlyState(CorporateBond.State.MATURED)
    {
        require(redemptionRate == 0, "Bond: already repaid");
        require(rate > 0, "Bond: zero rate");
        _validateEmergencyRate(rate);
        require(
            block.timestamp >= terms.maturityDate + EMERGENCY_GRACE_PERIOD,
            "Bond: grace period not expired"
        );
        require(proposedEmergencyRedemptionRate == 0, "Bond: proposal already pending");
        proposedEmergencyRedemptionRate = rate;
        proposedEmergencyRedemptionTimestamp = block.timestamp + EMERGENCY_REDEMPTION_DELAY;
        emit EmergencyRedemptionProposed(rate, proposedEmergencyRedemptionTimestamp);
    }

    function _validateEmergencyRate(uint256 rate) private view {
        require(rate % PRECISION == 0 && rate / PRECISION <= terms.faceValue, "Bond: invalid recovery rate");
    }

    function executeEmergencyRedemptionRate()
        external
        nonReentrant
        onlyRole(ADMIN_ROLE)
        onlyState(CorporateBond.State.MATURED)
    {
        require(redemptionRate == 0, "Bond: already repaid");
        uint256 rate = proposedEmergencyRedemptionRate;
        require(rate > 0, "Bond: no proposal pending");
        require(block.timestamp >= proposedEmergencyRedemptionTimestamp, "Bond: timelocked");
        // Fund the settlement separately. Existing coupons and unspent
        // buyback balances are already owed to their respective owners.
        _validateEmergencyRate(rate);
        uint256 funding = couponEligibleSupply * (rate / PRECISION);
        require(funding > 0, "Bond: zero funding");
        _provision(funding);
        defaultSupply = couponEligibleSupply;
        redemptionRate = rate;
        proposedEmergencyRedemptionRate = 0;
        proposedEmergencyRedemptionTimestamp = 0;
        emit EmergencyRedemptionExecuted(rate);
    }

    function cancelEmergencyRedemptionRate() external onlyRole(ADMIN_ROLE) {
        uint256 cancelled = proposedEmergencyRedemptionRate;
        require(cancelled > 0, "Bond: no proposal pending");
        proposedEmergencyRedemptionRate = 0;
        proposedEmergencyRedemptionTimestamp = 0;
        emit EmergencyRedemptionCancelled(cancelled);
    }

    function setName(string calldata newName) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(bytes(newName).length > 0, "Bond: empty name");
        _tokenName = newName;
        emit IERC3643.UpdatedTokenInformation(_tokenName, _tokenSymbol, decimals(), TOKEN_VERSION, _tokenOnchainID);
    }

    function setSymbol(string calldata newSymbol) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(bytes(newSymbol).length > 0, "Bond: empty symbol");
        _tokenSymbol = newSymbol;
        emit IERC3643.UpdatedTokenInformation(_tokenName, _tokenSymbol, decimals(), TOKEN_VERSION, _tokenOnchainID);
    }

    function setOnchainID(address newOnchainID) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _tokenOnchainID = newOnchainID;
        emit IERC3643.UpdatedTokenInformation(_tokenName, _tokenSymbol, decimals(), TOKEN_VERSION, _tokenOnchainID);
    }

    function setIdentityRegistry(address newIdentityRegistry) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setIdentityRegistry(newIdentityRegistry);
    }

    function setCompliance(address newCompliance) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setCompliance(newCompliance);
    }

    function _setIdentityRegistry(address newIdentityRegistry) internal {
        require(newIdentityRegistry != address(0), "Bond: zero identity registry");
        require(newIdentityRegistry.code.length > 0, "Bond: invalid identity registry");
        _identityRegistry = IIdentityRegistry(newIdentityRegistry);
        emit IERC3643.IdentityRegistryAdded(newIdentityRegistry);
    }

    function _setComplianceInitial(address newCompliance) internal {
        require(newCompliance != address(0), "Bond: zero compliance");
        _tokenCompliance = ICompliance(newCompliance);
        emit IERC3643.ComplianceAdded(newCompliance);
    }

    function _setCompliance(address newCompliance) internal {
        require(newCompliance != address(0), "Bond: zero compliance");
        require(
            ICompliance(newCompliance).isTokenBound(address(this)),
            "Bond: not bound on new compliance"
        );
        if (newCompliance != address(_tokenCompliance) && _tokenCompliance.isTokenBound(address(this))) {
            _tokenCompliance.unbindToken(address(this));
        }
        _tokenCompliance = ICompliance(newCompliance);
        emit IERC3643.ComplianceAdded(newCompliance);
    }
}
