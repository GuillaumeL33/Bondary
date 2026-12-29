// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ComplianceManager} from "./ComplianceManager.sol";
import {BondaryFeeCollector} from "./BondaryFeeCollector.sol";
import {BondFactory} from "./BondFactory.sol";
import {CorporateBond} from "./CorporateBond.sol";

/**
 * @title BondaryMarketplace
 * @notice Marché secondaire peer-to-peer pour les obligations corporate Bondary.
 *
 *         Pourquoi un order book et non un AMM standard (Uniswap) ?
 *         Les bonds sont des security tokens (MiFID II) : seules les adresses KYC
 *         validées peuvent les détenir. Un AMM public permettrait à n'importe qui
 *         d'acheter, violant la réglementation. Ici, chaque trade vérifie que
 *         l'acheteur est isVerified() dans ComplianceManager.
 *
 *         Tarification :
 *           pricePerBond est exprimé en wei du token de paiement par bond entier.
 *           Les bonds ont 0 décimales, donc : totalCost = bonds × pricePerBond.
 *
 *         Frais :
 *           tradingFeeBps       : prélevé sur chaque trade (revenu plateforme)
 *           earlyExitPenaltyBps : prélevé en plus si le bond est en état ACTIVE
 *                                 (incite les investisseurs à rester jusqu'à maturité)
 */
contract BondaryMarketplace is AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    uint256 public constant MAX_FEE_BPS     = 1_000; // 10% plafond
    uint256 public constant BPS_DENOMINATOR = 10_000;

    ComplianceManager   public immutable compliance;
    BondaryFeeCollector public immutable feeCollector;
    BondFactory         public immutable factory;

    uint256 public tradingFeeBps;        // ex: 50 = 0.50%
    uint256 public earlyExitPenaltyBps;  // ex: 200 = 2.00%

    uint256 private _nextOrderId;

    struct Order {
        address bond;                   // Adresse du proxy CorporateBond
        address seller;                 // Vendeur des bonds
        uint256 bondAmount;             // Nombre de bonds entiers à vendre
        uint256 pricePerBond;           // Prix en wei du payment token par bond entier
        uint256 tradingFeeBpsSnapshot;  // Frais fixés à la création (anti front-running)
        uint256 penaltyFeeBpsSnapshot;  // Pénalité fixée à la création (anti front-running)
        bool    active;
    }

    mapping(uint256 => Order) public orders;
    mapping(uint256 => uint256) private _couponAtListing;
    event EscrowCouponsPaid(uint256 indexed orderId, address indexed recipient, uint256 amount);

    // ─────────────────────────────────────────────────────────────────────────
    //  Events
    // ─────────────────────────────────────────────────────────────────────────

    event OrderCreated(
        uint256 indexed orderId,
        address indexed bond,
        address indexed seller,
        uint256 bondAmount,
        uint256 pricePerBond
    );
    event OrderFilled(
        uint256 indexed orderId,
        address indexed buyer,
        uint256 bondAmount,
        uint256 totalCost,
        uint256 tradingFee,
        uint256 penaltyFee
    );
    event OrderCancelled(uint256 indexed orderId);
    event EscrowedBondsRecovered(
        uint256 indexed orderId,
        address indexed revokedSeller,
        address indexed newRecipient,
        uint256 bondAmount
    );
    event FeesUpdated(uint256 tradingFeeBps, uint256 earlyExitPenaltyBps);

    // ─────────────────────────────────────────────────────────────────────────
    //  Constructor
    // ─────────────────────────────────────────────────────────────────────────

    constructor(
        address admin,
        address _compliance,
        address _feeCollector,
        address _factory,
        uint256 _tradingFeeBps,
        uint256 _earlyExitPenaltyBps
    ) {
        require(admin         != address(0), "Marketplace: zero admin");
        require(_compliance   != address(0), "Marketplace: zero compliance");
        require(_feeCollector != address(0), "Marketplace: zero feeCollector");
        require(_factory      != address(0), "Marketplace: zero factory");
        require(_tradingFeeBps       <= MAX_FEE_BPS, "Marketplace: trading fee too high");
        require(_earlyExitPenaltyBps <= MAX_FEE_BPS, "Marketplace: penalty too high");

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE,         admin);

        compliance   = ComplianceManager(_compliance);
        feeCollector = BondaryFeeCollector(_feeCollector);
        factory      = BondFactory(_factory);

        tradingFeeBps       = _tradingFeeBps;
        earlyExitPenaltyBps = _earlyExitPenaltyBps;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Order management
    // ─────────────────────────────────────────────────────────────────────────

    /**
     * @notice Crée un ordre de vente. Les bonds sont séquestrés dans ce contrat.
     * @param bond          Adresse du CorporateBond dont on vend les bonds
     * @param bondAmount    Nombre de bonds entiers à vendre
     * @param pricePerBond  Prix en wei du payment token par bond entier
     *                      Ex : bond USDC à 1020 USDC → pricePerBond = 1020e6
     * @return orderId      Identifiant de l'ordre
     */
    function createSellOrder(
        address bond,
        uint256 bondAmount,
        uint256 pricePerBond
    ) external nonReentrant whenNotPaused returns (uint256 orderId) {
        require(factory.isOfficialBond(bond),         "Marketplace: not official bond");
        require(feeCollector.hasRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), address(this)), "Marketplace: unauthorized escrow");
        require(_verified(bond, msg.sender),    "Marketplace: seller not compliant");
        require(bondAmount > 0,                       "Marketplace: zero amount");
        require(pricePerBond > 0,                     "Marketplace: zero price");
        CorporateBond cb = CorporateBond(bond);
        require(
            cb.state() == CorporateBond.State.ACTIVE && block.timestamp < cb.getTerms().maturityDate,
            "Marketplace: bond not active"
        );
        require(
            IERC20(bond).balanceOf(msg.sender) >= bondAmount,
            "Marketplace: insufficient bonds"
        );

        // Séquestre les bonds dans ce contrat
        // Ce contrat doit être isVerified() dans ComplianceManager
        IERC20(bond).safeTransferFrom(msg.sender, address(this), bondAmount);

        orderId = _nextOrderId++;
        _couponAtListing[orderId] = cb.totalCouponPerToken();
        orders[orderId] = Order({
            bond:                  bond,
            seller:                msg.sender,
            bondAmount:            bondAmount,
            pricePerBond:          pricePerBond,
            tradingFeeBpsSnapshot: tradingFeeBps,
            penaltyFeeBpsSnapshot: earlyExitPenaltyBps,
            active:                true
        });

        emit OrderCreated(orderId, bond, msg.sender, bondAmount, pricePerBond);
    }

    /**
     * @notice Exécute un ordre de vente.
     *         Vérifie la conformité KYC/AML de l'acheteur, prélève les frais,
     *         transfère les bonds.
     * @param orderId  Identifiant de l'ordre à exécuter
     */
    function fillOrder(uint256 orderId) external nonReentrant whenNotPaused {
        Order storage order = orders[orderId];
        require(order.active,                          "Marketplace: order not active");
        require(_verified(order.bond, msg.sender),     "Marketplace: buyer not compliant");
        require(msg.sender != order.seller,            "Marketplace: self-trade");

        CorporateBond cb = CorporateBond(order.bond);
        // The bond transfer checks the escrow as sender. Recheck the seller
        // separately in case the registry or freeze status changed since listing.
        require(
            _verified(order.bond, order.seller),
            "Marketplace: seller not compliant"
        );
        require(!cb.isFrozen(order.seller), "Marketplace: seller frozen");
        address paymentToken = cb.getTerms().paymentToken;
        require(paymentToken != address(0), "Marketplace: zero payment token");
        address seller = order.seller;
        address bond = order.bond;
        uint256 bondAmount = order.bondAmount;

        // totalCost = bondAmount × pricePerBond (bonds ont 0 décimales)
        uint256 totalCost = bondAmount * order.pricePerBond;
        require(totalCost > 0, "Marketplace: zero cost");

        // Utilise le snapshot de frais enregistré à la création de l'ordre.
        // Protège le vendeur contre une hausse de frais (front-running admin/MEV).
        uint256 tradingFee = (totalCost * order.tradingFeeBpsSnapshot) / BPS_DENOMINATOR;

        // Pénalité de sortie anticipée si le bond est encore ACTIVE (avant maturité)
        uint256 penaltyFee = 0;
        if (block.timestamp < cb.getTerms().maturityDate) {
            penaltyFee = (totalCost * order.penaltyFeeBpsSnapshot) / BPS_DENOMINATOR;
        }

        uint256 totalFees      = tradingFee + penaltyFee;
        uint256 sellerReceives = totalCost - totalFees;
        require(sellerReceives > 0, "Marketplace: zero seller proceeds");
        order.active = false;

        // Paiement acheteur → vendeur (net de frais)
        _payExact(IERC20(paymentToken), seller, sellerReceives);

        // Paiement acheteur → FeeCollector
        if (totalFees > 0) {
            _payExact(IERC20(paymentToken), address(feeCollector), totalFees);
            if (tradingFee > 0) {
                feeCollector.notifyFeeReceived(
                    paymentToken, tradingFee, BondaryFeeCollector.FeeType.MARKETPLACE
                );
            }
            if (penaltyFee > 0) {
                feeCollector.notifyFeeReceived(
                    paymentToken, penaltyFee, BondaryFeeCollector.FeeType.PENALTY
                );
            }
        }

        // Transfert des bonds séquestrés → acheteur
        IERC20(bond).safeTransfer(msg.sender, bondAmount);

        _settleCoupons(orderId, seller);
        emit OrderFilled(orderId, msg.sender, bondAmount, totalCost, tradingFee, penaltyFee);
    }

    /**
     * @notice Annule un ordre et restitue les bonds au vendeur.
     *         Seul le vendeur ou un ADMIN peut annuler.
     */
    function cancelOrder(uint256 orderId) external nonReentrant whenNotPaused {
        Order storage order = orders[orderId];
        require(order.active, "Marketplace: order not active");
        require(
            order.seller == msg.sender || hasRole(ADMIN_ROLE, msg.sender),
            "Marketplace: not authorized"
        );

        require(_verified(order.bond, order.seller), "Marketplace: seller not compliant");
        order.active = false;
        IERC20(order.bond).safeTransfer(order.seller, order.bondAmount);
        _settleCoupons(orderId, order.seller);
        emit OrderCancelled(orderId);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Admin
    // ─────────────────────────────────────────────────────────────────────────

    /**
     * @notice Récupère des bonds bloqués dans ce contrat quand le KYC d'un vendeur
     *         a été révoqué après la création de l'ordre.
     *         Dans ce cas, cancelOrder() échouerait car le bond._update rejette
     *         les transferts vers une adresse non-compliant.
     *         L'ADMIN peut rediriger les bonds vers une adresse KYC valide désignée
     *         légalement (par le vendeur ou par décision réglementaire).
     * @param orderId       Ordre dont les bonds sont bloqués
     * @param newRecipient  Adresse KYC valide qui recevra les bonds
     */
    function recoverEscrowedBonds(uint256 orderId, address newRecipient)
        external
        nonReentrant
        onlyRole(ADMIN_ROLE)
    {
        Order storage order = orders[orderId];
        require(order.active,                           "Marketplace: order not active");
        require(!_verified(order.bond, order.seller),   "Marketplace: seller still compliant");
        require(_verified(order.bond, newRecipient),    "Marketplace: recipient not compliant");

        address bond      = order.bond;
        uint256 amount    = order.bondAmount;
        address seller    = order.seller;

        order.active = false;
        IERC20(bond).safeTransfer(newRecipient, amount);

        _settleCoupons(orderId, newRecipient);
        emit EscrowedBondsRecovered(orderId, seller, newRecipient, amount);
    }

    /// Collect funded coupons without cancelling the listing. Only the
    /// order owner may advance its checkpoint while the escrow remains open.
    function claimOrderCoupons(uint256 orderId) external nonReentrant whenNotPaused {
        Order storage order = orders[orderId];
        require(order.active && order.seller == msg.sender, "Marketplace: not active seller");
        require(_verified(order.bond, msg.sender), "Marketplace: seller not compliant");
        _settleCoupons(orderId, msg.sender);
    }

    function _verified(address bond, address wallet) private view returns (bool) {
        CorporateBond cb = CorporateBond(bond);
        return compliance.isVerified(wallet) && cb.identityRegistry().isVerified(wallet)
            && cb.compliance().canTransfer(address(0), wallet, 0);
    }

    function _settleCoupons(uint256 orderId, address recipient) private {
        Order storage order = orders[orderId];
        CorporateBond bond = CorporateBond(order.bond);
        uint256 index = bond.totalCouponPerToken();
        uint256 scaled = order.bondAmount * (index - _couponAtListing[orderId]);
        if (order.active) _couponAtListing[orderId] = index;
        else delete _couponAtListing[orderId];
        if (scaled == 0 && (order.active || block.timestamp < bond.getTerms().maturityDate)) return;
        bond.distributeEscrow(recipient, scaled, order.active ? 0 : order.bondAmount);
        emit EscrowCouponsPaid(orderId, recipient, scaled / bond.PRECISION());
    }

    error InexactPayment();

    function _payExact(IERC20 token, address recipient, uint256 amount) private {
        uint256 debit = token.balanceOf(msg.sender);
        uint256 credit = token.balanceOf(recipient);
        token.safeTransferFrom(msg.sender, recipient, amount);
        if (token.balanceOf(msg.sender) != debit - amount || token.balanceOf(recipient) != credit + amount)
            revert InexactPayment();
    }

    function updateFees(uint256 _tradingFeeBps, uint256 _earlyExitPenaltyBps)
        external
        onlyRole(ADMIN_ROLE)
    {
        require(_tradingFeeBps       <= MAX_FEE_BPS, "Marketplace: trading fee too high");
        require(_earlyExitPenaltyBps <= MAX_FEE_BPS, "Marketplace: penalty too high");
        tradingFeeBps       = _tradingFeeBps;
        earlyExitPenaltyBps = _earlyExitPenaltyBps;
        emit FeesUpdated(_tradingFeeBps, _earlyExitPenaltyBps);
    }

    function pause()   external onlyRole(ADMIN_ROLE) { _pause(); }
    function unpause() external onlyRole(ADMIN_ROLE) { _unpause(); }

    // ─────────────────────────────────────────────────────────────────────────
    //  Views
    // ─────────────────────────────────────────────────────────────────────────

    function getOrder(uint256 orderId) external view returns (Order memory) {
        return orders[orderId];
    }

    function nextOrderId() external view returns (uint256) {
        return _nextOrderId;
    }
}
