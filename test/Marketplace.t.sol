// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {CorporateBond} from "../src/CorporateBond.sol";
import {BondFactory} from "../src/BondFactory.sol";
import {BondaryMarketplace} from "../src/BondaryMarketplace.sol";
import {ComplianceManager} from "../src/ComplianceManager.sol";
import {BondaryFeeCollector} from "../src/BondaryFeeCollector.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";

/**
 * @title MarketplaceTest
 * @notice Tests pour BondaryMarketplace (order book secondaire).
 *
 *  Setup :
 *    - 1 bond COUPON activé, alice détient 500 bonds, bob 300 bonds
 *    - alice crée un ordre de vente → charlie achète
 *    - Tests de frais, pénalité sortie anticipée, annulation, KYC
 */
contract MarketplaceTest is Test {
    // ─── Actors ──────────────────────────────────────────────────────────────
    address admin   = makeAddr("admin");
    address issuer  = makeAddr("issuer");
    address alice   = makeAddr("alice");
    address bob     = makeAddr("bob");
    address charlie = makeAddr("charlie"); // buyer (gets KYC'd in setUp)
    address dave    = makeAddr("dave");    // no KYC

    // ─── Contracts ───────────────────────────────────────────────────────────
    ERC20Mock           usdc;
    ComplianceManager   compliance;
    BondaryFeeCollector feeCollector;
    BondFactory         factory;
    BondaryMarketplace  marketplace;
    CorporateBond       bond;

    // ─── Constants ───────────────────────────────────────────────────────────
    uint256 constant FACE_VALUE       = 1_000e6;
    uint256 constant TOTAL_ISSUANCE   = 1_000;
    uint256 constant SOFT_CAP         = 800;
    uint256 constant SETUP_FEE_BPS    = 100;
    uint256 constant COUPON_FEE_BPS   = 50;
    uint256 constant TRADING_FEE_BPS  = 50;   // 0.5%
    uint256 constant PENALTY_BPS      = 200;  // 2.0%

    uint256 subscriptionEnd;
    uint256 maturityDate;

    // ─── setUp ───────────────────────────────────────────────────────────────

    function setUp() public {
        subscriptionEnd = block.timestamp + 7 days;
        maturityDate    = block.timestamp + 365 days;

        usdc = new ERC20Mock();

        compliance   = new ComplianceManager(admin);
        feeCollector = new BondaryFeeCollector(admin);

        CorporateBond impl = new CorporateBond();
        factory = new BondFactory(admin, address(impl), address(compliance), address(feeCollector));

        marketplace = new BondaryMarketplace(
            admin,
            address(compliance),
            address(feeCollector),
            address(factory),
            TRADING_FEE_BPS,
            PENALTY_BPS
        );

        // KYC all participants
        vm.startPrank(admin);
        compliance.whitelist(alice);
        compliance.whitelist(bob);
        compliance.whitelist(charlie);
        compliance.whitelist(issuer);
        factory.setPaymentTokenAllowed(address(usdc), true);
        compliance.grantRole(compliance.COMPLIANCE_ADMIN_ROLE(), address(factory));
        // Grant factory DEFAULT_ADMIN_ROLE on feeCollector so it can auto-grant
        // AUTHORIZED_SOURCE_ROLE to each bond it creates
        feeCollector.grantRole(feeCollector.DEFAULT_ADMIN_ROLE(), address(factory));
        // Grant marketplace AUTHORIZED_SOURCE_ROLE so it can notify fees
        feeCollector.grantRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), address(marketplace));
        vm.stopPrank();

        // Create bond through factory
        CorporateBond.BondTerms memory terms = CorporateBond.BondTerms({
            faceValue:           FACE_VALUE,
            totalIssuance:       TOTAL_ISSUANCE,
            softCap:             SOFT_CAP,
            issuancePrice:       FACE_VALUE,
            minInvestment:       FACE_VALUE,
            couponRate:          800,
            maturityDate:        maturityDate,
            couponFrequency:     90 days,
            paymentMode:         CorporateBond.PaymentMode.COUPON,
            earlyBuybackEnabled: true,
            subscriptionEnd:     subscriptionEnd,
            paymentToken:        address(usdc),
            issuer:              issuer
        });

        vm.prank(admin);
        address bondAddr = factory.createBond(
            "Test Bond", "TB", terms, SETUP_FEE_BPS, COUPON_FEE_BPS, admin
        );
        bond = CorporateBond(bondAddr);

        // Whitelist marketplace (holds bonds during escrow)
        vm.prank(admin);
        compliance.whitelist(address(marketplace));

        // Alice and bob subscribe
        uint256 aliceCost = 500 * FACE_VALUE;
        uint256 bobCost   = 300 * FACE_VALUE;
        usdc.mint(alice, aliceCost);
        usdc.mint(bob,   bobCost);

        vm.startPrank(alice);
        usdc.approve(address(bond), aliceCost);
        bond.subscribe(500);
        vm.stopPrank();

        vm.startPrank(bob);
        usdc.approve(address(bond), bobCost);
        bond.subscribe(300);
        vm.stopPrank();

        // Activate bond
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        bond.activateBond();

        // Claim allocations
        vm.prank(alice);
        bond.claimAllocation();
        vm.prank(bob);
        bond.claimAllocation();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  1. CREATE SELL ORDER
    // ─────────────────────────────────────────────────────────────────────────

    function test_CreateSellOrder_Success() public {
        uint256 pricePerBond = 1_050e6; // 1050 USDC per bond

        vm.startPrank(alice);
        bond.approve(address(marketplace), 100);
        uint256 orderId = marketplace.createSellOrder(address(bond), 100, pricePerBond);
        vm.stopPrank();

        BondaryMarketplace.Order memory order = marketplace.getOrder(orderId);
        assertEq(order.bond,         address(bond));
        assertEq(order.seller,       alice);
        assertEq(order.bondAmount,   100);
        assertEq(order.pricePerBond, pricePerBond);
        assertTrue(order.active);

        // Bonds are escrowed in marketplace
        assertEq(bond.balanceOf(address(marketplace)), 100);
        assertEq(bond.balanceOf(alice), 400);
    }

    function test_CreateSellOrder_RevertIfNotOfficialBond() public {
        address fakeBond = makeAddr("fakeBond");
        vm.prank(alice);
        vm.expectRevert("Marketplace: not official bond");
        marketplace.createSellOrder(fakeBond, 10, FACE_VALUE);
    }

    function test_CreateSellOrder_RevertIfNotCompliant() public {
        vm.prank(dave); // not KYC'd
        vm.expectRevert("Marketplace: seller not compliant");
        marketplace.createSellOrder(address(bond), 10, FACE_VALUE);
    }

    function test_CreateSellOrder_RevertIfInsufficientBonds() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 1000);
        vm.expectRevert("Marketplace: insufficient bonds");
        marketplace.createSellOrder(address(bond), 600, FACE_VALUE); // alice has 500
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  2. FILL ORDER (avec pénalité — bond encore ACTIVE)
    // ─────────────────────────────────────────────────────────────────────────

    function test_FillOrder_WithEarlyExitPenalty() public {
        uint256 pricePerBond = 1_050e6;
        uint256 bondAmount   = 100;

        vm.startPrank(alice);
        bond.approve(address(marketplace), bondAmount);
        uint256 orderId = marketplace.createSellOrder(address(bond), bondAmount, pricePerBond);
        vm.stopPrank();

        uint256 totalCost    = bondAmount * pricePerBond;
        uint256 tradingFee   = totalCost * TRADING_FEE_BPS / 10_000;
        uint256 penaltyFee   = totalCost * PENALTY_BPS / 10_000;
        uint256 totalFees    = tradingFee + penaltyFee;

        usdc.mint(charlie, totalCost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), totalCost);
        marketplace.fillOrder(orderId);
        vm.stopPrank();

        // Charlie receives bonds
        assertEq(bond.balanceOf(charlie), bondAmount);
        // Alice receives net amount
        // (note: alice had her balance from the subscription. setUp() minted exact amounts)
        // Alice net receive = totalCost - tradingFee - penaltyFee
        assertEq(usdc.balanceOf(alice), totalCost - totalFees);
        // Check order is inactive
        assertFalse(marketplace.getOrder(orderId).active);
        // FeeCollector received fees
        assertGt(usdc.balanceOf(address(feeCollector)), 0);
        // Verify fee amounts in feeCollector
        // (setup fee was already in feeCollector from activation; add new fees)
        uint256 fcBalance = usdc.balanceOf(address(feeCollector));
        uint256 setupFee  = (800 * FACE_VALUE) * SETUP_FEE_BPS / 10_000;
        assertEq(fcBalance, setupFee + totalFees);
    }

    function test_FillOrder_NoEarlyExitPenalty_AtMaturity() public {
        uint256 pricePerBond = 1_000e6;
        uint256 bondAmount   = 50;

        vm.startPrank(alice);
        bond.approve(address(marketplace), bondAmount);
        uint256 orderId = marketplace.createSellOrder(address(bond), bondAmount, pricePerBond);
        vm.stopPrank();

        uint256 totalCost  = bondAmount * pricePerBond;
        uint256 tradingFee = totalCost * TRADING_FEE_BPS / 10_000;
        // A pre-existing order can settle at maturity, without a penalty.
        vm.warp(maturityDate + 1);
        bond.signalMaturity();

        usdc.mint(charlie, totalCost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), totalCost);
        marketplace.fillOrder(orderId);
        vm.stopPrank();

        assertEq(bond.balanceOf(charlie), bondAmount);

        uint256 setupFee = (800 * FACE_VALUE) * SETUP_FEE_BPS / 10_000;
        assertEq(usdc.balanceOf(address(feeCollector)), setupFee + tradingFee);
    }

    function test_FillOrder_RevertIfBuyerNotCompliant() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 50);
        uint256 orderId = marketplace.createSellOrder(address(bond), 50, FACE_VALUE);
        vm.stopPrank();

        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(dave, cost);
        vm.startPrank(dave);
        usdc.approve(address(marketplace), cost);
        vm.expectRevert("Marketplace: buyer not compliant");
        marketplace.fillOrder(orderId);
        vm.stopPrank();
    }

    function test_FillOrder_RevertIfSellerNotCompliant() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 50);
        uint256 orderId = marketplace.createSellOrder(address(bond), 50, FACE_VALUE);
        vm.stopPrank();

        vm.prank(admin);
        compliance.revoke(alice);

        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), cost);
        vm.expectRevert("Marketplace: seller not compliant");
        marketplace.fillOrder(orderId);
        vm.stopPrank();
    }

    function test_FillOrder_RespectsSellerFreezeAfterListing() public {
        uint256 id = _list(alice, 50);
        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.prank(charlie);
        usdc.approve(address(marketplace), cost);
        vm.prank(admin);
        bond.setAddressFrozen(alice, true);

        vm.expectRevert("Marketplace: seller frozen");
        vm.prank(charlie);
        marketplace.fillOrder(id);
        assertTrue(marketplace.getOrder(id).active);
        assertEq(usdc.balanceOf(charlie), cost);
        assertEq(bond.balanceOf(address(marketplace)), 50);

        vm.prank(admin);
        bond.setAddressFrozen(alice, false);
        vm.prank(charlie);
        marketplace.fillOrder(id);
        assertEq(bond.balanceOf(charlie), 50);
        assertEq(usdc.balanceOf(charlie), 0);
    }

    function test_FillOrder_RechecksSellerAfterRegistryChange() public {
        uint256 id = _list(alice, 50);
        ComplianceManager registry = new ComplianceManager(admin);
        vm.startPrank(admin);
        registry.whitelist(address(marketplace));
        registry.whitelist(charlie);
        bond.setIdentityRegistry(address(registry));
        vm.stopPrank();

        assertTrue(compliance.isVerified(alice));
        assertFalse(registry.isVerified(alice));
        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), cost);
        vm.expectRevert("Marketplace: seller not compliant");
        marketplace.fillOrder(id);
        vm.stopPrank();
        assertTrue(marketplace.getOrder(id).active);
        assertEq(usdc.balanceOf(charlie), cost);
        vm.prank(alice);
        vm.expectRevert("Marketplace: seller not compliant");
        marketplace.cancelOrder(id);
        vm.startPrank(admin);
        vm.expectRevert("Marketplace: recipient not compliant");
        marketplace.recoverEscrowedBonds(id, bob);
        uint256 beforeBalance = bond.balanceOf(charlie);
        marketplace.recoverEscrowedBonds(id, charlie);
        vm.stopPrank();
        assertEq(bond.balanceOf(charlie), beforeBalance + 50);
        assertFalse(marketplace.getOrder(id).active);
    }

    function test_FillOrder_RevertIfSelfTrade() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 50);
        uint256 orderId = marketplace.createSellOrder(address(bond), 50, FACE_VALUE);
        vm.stopPrank();

        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(alice, cost);
        vm.startPrank(alice);
        usdc.approve(address(marketplace), cost);
        vm.expectRevert("Marketplace: self-trade");
        marketplace.fillOrder(orderId);
        vm.stopPrank();
    }

    function test_FillOrder_RevertIfAlreadyFilled() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 50);
        uint256 orderId = marketplace.createSellOrder(address(bond), 50, FACE_VALUE);
        vm.stopPrank();

        uint256 cost = 50 * FACE_VALUE;
        usdc.mint(charlie, cost * 2);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), cost * 2);
        marketplace.fillOrder(orderId);
        vm.expectRevert("Marketplace: order not active");
        marketplace.fillOrder(orderId);
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  3. CANCEL ORDER
    // ─────────────────────────────────────────────────────────────────────────

    function test_CancelOrder_BySeller() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 100);
        uint256 orderId = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        vm.stopPrank();

        assertEq(bond.balanceOf(alice), 400);

        vm.prank(alice);
        marketplace.cancelOrder(orderId);

        // Bonds returned to alice
        assertEq(bond.balanceOf(alice), 500);
        assertFalse(marketplace.getOrder(orderId).active);
    }

    function test_CancelOrder_ByAdmin() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 100);
        uint256 orderId = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        vm.stopPrank();

        vm.prank(admin);
        marketplace.cancelOrder(orderId);

        assertEq(bond.balanceOf(alice), 500);
    }

    function test_CancelOrder_RevertIfNotAuthorized() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 100);
        uint256 orderId = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        vm.stopPrank();

        vm.prank(charlie);
        vm.expectRevert("Marketplace: not authorized");
        marketplace.cancelOrder(orderId);
    }

    function test_CancelOrder_RevertIfAlreadyCancelled() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 100);
        uint256 orderId = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        vm.stopPrank();

        vm.prank(alice);
        marketplace.cancelOrder(orderId);

        vm.prank(alice);
        vm.expectRevert("Marketplace: order not active");
        marketplace.cancelOrder(orderId);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  4. ADMIN FUNCTIONS
    // ─────────────────────────────────────────────────────────────────────────

    function test_UpdateFees() public {
        vm.prank(admin);
        marketplace.updateFees(100, 300);

        assertEq(marketplace.tradingFeeBps(), 100);
        assertEq(marketplace.earlyExitPenaltyBps(), 300);
    }

    function test_UpdateFees_RevertIfTooHigh() public {
        vm.prank(admin);
        vm.expectRevert("Marketplace: trading fee too high");
        marketplace.updateFees(1_001, 200);
    }

    function test_UpdateFees_RevertIfNotAdmin() public {
        vm.prank(alice);
        vm.expectRevert();
        marketplace.updateFees(100, 200);
    }

    function test_Pause_BlocksCreateOrder() public {
        vm.prank(admin);
        marketplace.pause();

        vm.startPrank(alice);
        bond.approve(address(marketplace), 10);
        vm.expectRevert();
        marketplace.createSellOrder(address(bond), 10, FACE_VALUE);
        vm.stopPrank();
    }

    function test_Pause_BlocksFillOrder() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 10);
        uint256 orderId = marketplace.createSellOrder(address(bond), 10, FACE_VALUE);
        vm.stopPrank();

        vm.prank(admin);
        marketplace.pause();

        usdc.mint(charlie, 10 * FACE_VALUE);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), 10 * FACE_VALUE);
        vm.expectRevert();
        marketplace.fillOrder(orderId);
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  5. BOND FACTORY REGISTRY
    // ─────────────────────────────────────────────────────────────────────────

    function test_Factory_IsOfficialBond() public view {
        assertTrue(factory.isOfficialBond(address(bond)));
    }

    function test_Factory_IsOfficialBond_False_ForRandom() public {
        address random = makeAddr("random");
        assertFalse(factory.isOfficialBond(random));
    }

    function test_Factory_BondCount() public view {
        assertEq(factory.bondCount(), 1);
    }

    function test_Factory_AllBonds() public view {
        address[] memory bonds = factory.allBonds();
        assertEq(bonds.length, 1);
        assertEq(bonds[0], address(bond));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  6. NEXT ORDER ID
    // ─────────────────────────────────────────────────────────────────────────

    function test_NextOrderId_Increments() public {
        vm.startPrank(alice);
        bond.approve(address(marketplace), 200);
        uint256 id0 = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        uint256 id1 = marketplace.createSellOrder(address(bond), 100, FACE_VALUE);
        vm.stopPrank();

        assertEq(id0, 0);
        assertEq(id1, 1);
        assertEq(marketplace.nextOrderId(), 2);
    }

    function _list(address seller, uint256 amount) internal returns (uint256 id) {
        vm.startPrank(seller);
        bond.approve(address(marketplace), amount);
        id = marketplace.createSellOrder(address(bond), amount, FACE_VALUE);
        vm.stopPrank();
    }

    function _coupon() internal {
        vm.warp(bond.nextCouponDate());
        vm.startPrank(issuer);
        usdc.approve(address(bond), bond.expectedCouponAmount());
        bond.payCoupon();
        vm.stopPrank();
    }

    function test_ConcurrentEscrowsPayOnlyTheirOwnCouponsOnFillAndCancel() public {
        uint256 aliceId = _list(alice, 100);
        _coupon();
        uint256 checkpoint = bond.totalCouponPerToken();
        uint256 bobId = _list(bob, 70);
        _coupon();
        uint256 index = bond.totalCouponPerToken();
        uint256 cost = 100 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), cost);
        marketplace.fillOrder(aliceId);
        vm.stopPrank();
        uint256 net = cost - cost * (TRADING_FEE_BPS + PENALTY_BPS) / 10_000;
        assertEq(usdc.balanceOf(alice), net + 100 * index / 1e18);
        assertEq(bond.pendingCoupons(charlie), 0);
        assertEq(usdc.balanceOf(bob), 0);
        vm.prank(bob);
        marketplace.cancelOrder(bobId);
        assertEq(usdc.balanceOf(bob), 70 * (index - checkpoint) / 1e18);
        assertLe(usdc.balanceOf(address(marketplace)), 1);
    }

    function test_RecoveryForRevokedSellerIncludesEscrowCoupons() public {
        uint256 id = _list(alice, 100);
        _coupon();
        uint256 coupon = bond.pendingCoupons(address(marketplace));
        assertGt(coupon, 0);
        vm.startPrank(admin);
        compliance.revoke(alice);
        marketplace.recoverEscrowedBonds(id, charlie);
        vm.stopPrank();
        assertEq(usdc.balanceOf(charlie), coupon);
        assertEq(bond.balanceOf(charlie), 100);
        assertFalse(marketplace.getOrder(id).active);
    }

    function test_NoNewOrdersOrExitPenaltyAtUnsignalledMaturity() public {
        uint256 id = _list(alice, 100);
        vm.warp(maturityDate);
        vm.prank(alice);
        vm.expectRevert("Marketplace: bond not active");
        marketplace.createSellOrder(address(bond), 1, FACE_VALUE);
        uint256 cost = 100 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), cost);
        marketplace.fillOrder(id);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), cost - cost * TRADING_FEE_BPS / 10_000);
    }

    function test_ClaimWhileListedAndNoDoublePayment() public {
        uint256 id = _list(alice, 17);
        _coupon();
        vm.prank(bob);
        vm.expectRevert("Marketplace: not active seller");
        marketplace.claimOrderCoupons(id);
        vm.startPrank(alice);
        marketplace.claimOrderCoupons(id);
        assertTrue(marketplace.getOrder(id).active);
        uint256 paid = usdc.balanceOf(alice);
        assertEq(paid, 17 * bond.totalCouponPerToken() / 1e18);
        marketplace.claimOrderCoupons(id);
        marketplace.cancelOrder(id);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), paid);
        assertEq(bond.pendingCoupons(alice) + paid, 500 * bond.totalCouponPerToken() / 1e18);
        assertEq(usdc.balanceOf(address(marketplace)), 0);
    }

    function testFuzz_SplitOrdersPreserveFractions(uint16 raw) public {
        uint256 n = bound(raw, 1, 499);
        uint256 first = _list(alice, n);
        uint256 second = _list(alice, 500 - n);
        _coupon();
        vm.startPrank(alice);
        marketplace.cancelOrder(second);
        marketplace.cancelOrder(first);
        vm.stopPrank();
        assertEq(bond.pendingCoupons(alice) + usdc.balanceOf(alice), 500 * bond.totalCouponPerToken() / 1e18);
        assertEq(bond.pendingCoupons(address(marketplace)), 0);
        assertEq(usdc.balanceOf(address(marketplace)), 0);
    }

    function test_LateCouponBelongsToListedSeller() public {
        uint256 id = _list(alice, 100);
        vm.warp(maturityDate);
        usdc.mint(charlie, 100 * FACE_VALUE);
        vm.startPrank(charlie);
        usdc.approve(address(marketplace), 100 * FACE_VALUE);
        marketplace.fillOrder(id);
        vm.stopPrank();
        _couponAtMaturity();
        assertEq(bond.pendingCoupons(charlie), 0);
        assertEq(bond.pendingCoupons(address(marketplace)), 0);
        assertEq(bond.pendingCoupons(alice), 500 * bond.totalCouponPerToken() / 1e18);
    }

    function _couponAtMaturity() private {
        vm.startPrank(issuer);
        usdc.approve(address(bond), bond.expectedCouponAmount());
        bond.payCoupon();
        vm.stopPrank();
    }

    function test_FinalAgentBurnClosesAndSettles() public {
        _coupon();
        vm.startPrank(admin);
        bond.burn(alice, 500);
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.ACTIVE));
        vm.expectRevert();
        bond.closeEmptyIssue();
        bond.burn(bob, 300);
        vm.stopPrank();
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.CLOSED));
        bond.settleCouponRounding(64);
        assertEq(bond.unallocatedCouponUnits(), 0);
        assertEq(bond.pendingCoupons(alice) + bond.pendingCoupons(bob), usdc.balanceOf(address(bond)));
    }

    function test_EscrowRejectsAgentAndDirectDeposits() public {
        address market = address(marketplace);
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.transfer(market, 1);
        uint256 first = _list(alice, 10);
        uint256 second = _list(bob, 20);
        vm.startPrank(admin);
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.forcedTransfer(market, charlie, 1);
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.forcedTransfer(alice, market, 1);
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.burn(market, 1);
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.freezePartialTokens(market, 1);
        vm.stopPrank();
        _coupon();
        vm.prank(bob);
        marketplace.cancelOrder(second);
        vm.prank(alice);
        marketplace.cancelOrder(first);
        assertEq(bond.balanceOf(alice), 500);
        assertEq(bond.balanceOf(bob), 300);
        assertEq(bond.balanceOf(market), 0);
    }

    function test_EmptyMaturedLegacyIssueCanCloseOnce() public {
        vm.startPrank(admin);
        bond.burn(alice, 500);
        bond.burn(bob, 300);
        vm.stopPrank();
        vm.record();
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.CLOSED));
        (bytes32[] memory slots,) = vm.accesses(address(bond));
        vm.store(address(bond), slots[slots.length - 1], bytes32(uint256(CorporateBond.State.MATURED)));
        bond.closeEmptyIssue();
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.CLOSED));
        vm.expectRevert();
        bond.closeEmptyIssue();
    }

    function test_LegacyCouponsWithoutEscrowBalance() public {
        address market = address(marketplace);
        vm.prank(alice);
        bond.approve(market, 5);
        vm.prank(market);
        bond.transferFrom(alice, market, 5);
        _coupon();
        vm.prank(market);
        bond.transfer(alice, 5);
        uint256 due = bond.pendingCoupons(market);
        assertGt(due, 0);
        uint256 beforeDue = bond.pendingCoupons(alice);
        vm.startPrank(admin);
        vm.expectRevert();
        bond.recoverLegacyEscrow(market, alice);
        marketplace.pause();
        bond.recoverLegacyEscrow(market, alice);
        vm.expectRevert();
        bond.recoverLegacyEscrow(market, alice);
        vm.stopPrank();
        assertEq(bond.pendingCoupons(market), 0);
        assertEq(bond.pendingCoupons(alice), beforeDue + due);
        assertEq(bond.balanceOf(alice), 500);
    }

    function test_LegacyRecoveryRequiresEmptyBookAndMovesCoupons() public {
        address market = address(marketplace);
        // Recreate an unattributed historical balance without a live order.
        vm.prank(alice);
        bond.approve(market, 5);
        vm.prank(market);
        bond.transferFrom(alice, market, 5);
        uint256 id = _list(bob, 20);
        _coupon();
        vm.startPrank(admin);
        marketplace.pause();
        vm.expectRevert(bytes4(keccak256("ProtectedEscrow()")));
        bond.recoverLegacyEscrow(market, alice);
        marketplace.unpause();
        marketplace.cancelOrder(id);
        marketplace.pause();
        vm.stopPrank();
        vm.expectRevert();
        bond.releaseLegacy(market, bob);
        vm.prank(admin);
        bond.recoverLegacyEscrow(market, alice);
        assertEq(bond.balanceOf(alice), 500);
        assertEq(bond.balanceOf(bob), 300);
        assertEq(bond.pendingCoupons(market), 0);
        assertEq(bond.pendingCoupons(alice), 500 * bond.totalCouponPerToken() / 1e18);
    }

    function test_FeesCannotReuseReceiptsAfterWithdrawal() public {
        uint256 initial = feeCollector.accountedFees(address(usdc));
        usdc.mint(address(feeCollector), 100);
        vm.startPrank(address(marketplace));
        feeCollector.notifyFeeReceived(address(usdc), 70, BondaryFeeCollector.FeeType.MARKETPLACE);
        feeCollector.notifyFeeReceived(address(usdc), 30, BondaryFeeCollector.FeeType.PENALTY);
        vm.expectRevert("FeeCollector: insufficient balance for fee");
        feeCollector.notifyFeeReceived(address(usdc), 1, BondaryFeeCollector.FeeType.PENALTY);
        vm.stopPrank();
        vm.prank(admin);
        feeCollector.withdraw(address(usdc), admin, 40);
        assertEq(feeCollector.accountedFees(address(usdc)), initial + 60);
        vm.prank(address(marketplace));
        vm.expectRevert("FeeCollector: insufficient balance for fee");
        feeCollector.notifyFeeReceived(address(usdc), 1, BondaryFeeCollector.FeeType.PENALTY);
    }

    function test_TaxOnSellerOrFeeRevertsWholeTrade() public {
        uint256 id = _list(alice, 1);
        usdc.mint(charlie, 2 * FACE_VALUE);
        vm.prank(charlie);
        usdc.approve(address(marketplace), 2 * FACE_VALUE);
        vm.etch(address(usdc), address(new ChangedToken()).code);
        for (uint256 i; i < 3; ++i) {
            ChangedToken(address(usdc)).configure(i == 0 ? alice : address(feeCollector), i == 2);
            vm.prank(charlie);
            vm.expectRevert(BondaryMarketplace.InexactPayment.selector);
            marketplace.fillOrder(id);
            assertTrue(marketplace.getOrder(id).active);
            assertEq(usdc.balanceOf(charlie), 2 * FACE_VALUE);
            assertEq(bond.balanceOf(address(marketplace)), 1);
        }
    }
}

contract ChangedToken is ERC20Mock {
    address private taxed;
    bool private surcharge;

    function configure(address recipient, bool extra) external {
        taxed = recipient;
        surcharge = extra;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (to == taxed) super._update(surcharge ? from : to, address(0), 1);
    }
}
