// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {CorporateBond, BondStorage} from "../src/CorporateBond.sol";
import {ComplianceManager} from "../src/ComplianceManager.sol";
import {BondaryFeeCollector} from "../src/BondaryFeeCollector.sol";
import {IIdentity} from "../src/interfaces/IERC3643.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";

contract MockIdentity is IIdentity {
    mapping(bytes32 => mapping(uint256 => bool)) private _purposes;

    function setKeyPurpose(address wallet, uint256 purpose, bool allowed) external {
        _purposes[keccak256(abi.encode(wallet))][purpose] = allowed;
    }

    function keyHasPurpose(bytes32 key, uint256 purpose) external view returns (bool) {
        return _purposes[key][purpose];
    }
}

/**
 * @title CorporateBondTest
 * @notice Full lifecycle tests for CorporateBond.
 *
 *  Setup global :
 *    - admin     : Bondary team wallet
 *    - issuer    : corporate borrower
 *    - alice/bob : KYC'd investors
 *    - charlie   : non-KYC'd address
 *    - USDC mock : 6 decimals
 *
 *  Bond par défaut (mode COUPON) :
 *    - totalIssuance = 1_000 bonds
 *    - softCap       = 800 bonds
 *    - issuancePrice = 1_000e6 USDC par bond
 *    - faceValue     = 1_000e6 USDC par bond
 *    - couponRate    = 800 BPS (8% annuel)
 *    - couponFreq    = 90 days (trimestriel)
 *    - maturity      = 365 days
 *    - subscriptionEnd = 7 days
 */
contract CorporateBondTest is Test {
    // ─── Actors ──────────────────────────────────────────────────────────────
    address admin   = makeAddr("admin");
    address issuer  = makeAddr("issuer");
    address alice   = makeAddr("alice");
    address bob     = makeAddr("bob");
    address charlie = makeAddr("charlie"); // not KYC'd

    // ─── Contracts ───────────────────────────────────────────────────────────
    ERC20Mock           usdc;
    ComplianceManager   compliance;
    BondaryFeeCollector feeCollector;
    CorporateBond       impl;
    CorporateBond       bond; // proxy

    // ─── Constants ───────────────────────────────────────────────────────────
    uint256 constant FACE_VALUE      = 1_000e6;   // 1 000 USDC par bond
    uint256 constant TOTAL_ISSUANCE  = 1_000;
    uint256 constant SOFT_CAP        = 800;
    uint256 constant COUPON_RATE_BPS = 800;        // 8%
    uint256 constant COUPON_FREQ     = 90 days;
    uint256 constant SETUP_FEE_BPS   = 100;        // 1%
    uint256 constant COUPON_FEE_BPS  = 50;         // 0.5%

    uint256 subscriptionEnd;
    uint256 maturityDate;

    // ─── Helpers ─────────────────────────────────────────────────────────────

    function _makeBondTerms(CorporateBond.PaymentMode mode)
        internal
        view
        returns (CorporateBond.BondTerms memory)
    {
        return CorporateBond.BondTerms({
            faceValue:          FACE_VALUE,
            totalIssuance:      TOTAL_ISSUANCE,
            softCap:            SOFT_CAP,
            issuancePrice:      FACE_VALUE,
            minInvestment:      FACE_VALUE, // 1 bond minimum
            couponRate:         COUPON_RATE_BPS,
            maturityDate:       maturityDate,
            couponFrequency:    COUPON_FREQ,
            paymentMode:        mode,
            earlyBuybackEnabled: true,
            subscriptionEnd:    subscriptionEnd,
            paymentToken:       address(usdc),
            issuer:             issuer
        });
    }

    function _deployBond(CorporateBond.PaymentMode mode) internal returns (CorporateBond) {
        bytes memory initData = abi.encodeCall(
            CorporateBond.initialize,
            (
                "Bondary Test Bond",
                "BTB",
                _makeBondTerms(mode),
                SETUP_FEE_BPS,
                COUPON_FEE_BPS,
                address(compliance),
                address(feeCollector),
                admin
            )
        );
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), initData);
        CorporateBond b = CorporateBond(address(proxy));
        // Mirror the factory wiring for proxies deployed directly in these tests.
        vm.startPrank(admin);
        compliance.bindToken(address(b));
        feeCollector.grantRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), address(b));
        vm.stopPrank();
        return b;
    }

    // Subscribe bondAmount bonds for investor from their wallet
    function _subscribe(CorporateBond b, address investor, uint256 bondAmount) internal {
        uint256 cost = bondAmount * FACE_VALUE;
        usdc.mint(investor, cost);
        vm.startPrank(investor);
        usdc.approve(address(b), cost);
        b.subscribe(bondAmount);
        vm.stopPrank();
    }

    // Activate the bond as admin
    function _activate(CorporateBond b) internal {
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        b.activateBond();
    }

    // ─── setUp ───────────────────────────────────────────────────────────────

    function setUp() public {
        subscriptionEnd = block.timestamp + 7 days;
        maturityDate    = block.timestamp + 365 days;

        // Tokens
        usdc = new ERC20Mock();

        // Infrastructure
        compliance   = new ComplianceManager(admin);
        feeCollector = new BondaryFeeCollector(admin);
        impl         = new CorporateBond();

        // KYC whitelist
        vm.startPrank(admin);
        compliance.whitelist(alice);
        compliance.whitelist(bob);
        compliance.whitelist(issuer);
        vm.stopPrank();

        // Deploy default COUPON bond
        bond = _deployBond(CorporateBond.PaymentMode.COUPON);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  1. SUBSCRIPTION TESTS
    // ─────────────────────────────────────────────────────────────────────────

    function test_PortfolioRecoveryIsAtomic() public {
        CorporateBond other = _deployBond(CorporateBond.PaymentMode.COUPON);
        _subscribe(bond, alice, 900);
        _subscribe(other, alice, 900);
        _activate(bond);
        _activate(other);
        _claim(alice);
        MockIdentity proof = new MockIdentity();
        proof.setKeyPurpose(bob, 1, true);
        vm.startPrank(admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(bond));
        vm.expectRevert("Compliance: use portfolio recovery");
        bond.recoveryAddress(alice, bob, address(proof));
        other.revokeRole(other.AGENT_ROLE(), admin);
        vm.expectRevert();
        compliance.recoverPortfolio(alice, bob, proof);
        assertTrue(compliance.isVerified(alice));
        assertEq(bond.balanceOf(alice), 900);
        other.grantRole(other.AGENT_ROLE(), admin);
        compliance.recoverPortfolio(alice, bob, proof);
        assertFalse(compliance.isVerified(alice));
        assertEq(bond.balanceOf(bob), 900);
        assertEq(other.subscriptions(bob), 900);
        vm.expectRevert("Compliance: retired wallet");
        compliance.whitelist(alice);
        vm.stopPrank();
        vm.prank(bob);
        other.claimAllocation();
        assertEq(other.balanceOf(bob), 900);
    }

    function test_RevokedSpenderCannotUseAllowance() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        _claim(alice);
        vm.prank(alice);
        bond.approve(issuer, 10);
        vm.prank(admin);
        compliance.revoke(issuer);
        vm.prank(issuer);
        vm.expectRevert();
        bond.transferFrom(alice, bob, 10);
        assertEq(bond.allowance(alice, issuer), 10);
    }

    function test_RestrictedRefundRemainsPayable() public {
        _subscribe(bond, alice, 100);
        vm.prank(admin);
        compliance.revoke(alice);
        vm.prank(alice);
        vm.expectRevert("Bond: holder restricted");
        bond.cancelSubscription();
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        bond.failBond();
        vm.prank(alice);
        vm.expectRevert("Bond: holder restricted");
        bond.claimRefund();
        assertEq(bond.paymentDeposited(alice), 100 * FACE_VALUE);
        vm.prank(admin);
        compliance.whitelist(alice);
        vm.prank(alice);
        bond.claimRefund();
        assertEq(usdc.balanceOf(alice), 100 * FACE_VALUE);
    }

    function test_IdentityRequiresCurrentManagementKey() public {
        MockIdentity proof = new MockIdentity();
        proof.setKeyPurpose(alice, 1, true);
        vm.startPrank(admin);
        vm.expectRevert("Compliance: use whitelist");
        compliance.registerIdentity(alice, IIdentity(alice), 250);
        compliance.registerIdentity(alice, proof, 250);
        vm.stopPrank();
        assertTrue(compliance.isVerified(alice));
        proof.setKeyPurpose(alice, 1, false);
        assertFalse(compliance.isVerified(alice));
        vm.prank(admin);
        vm.expectRevert("Compliance: identity downgrade");
        compliance.whitelist(alice);
    }

    function test_RecoveryRequiresRevocationAndOriginalIdentity() public {
        _subscribe(bond, alice, 100);
        MockIdentity original = new MockIdentity();
        MockIdentity other = new MockIdentity();
        original.setKeyPurpose(alice, 1, true);
        original.setKeyPurpose(bob, 1, true);
        other.setKeyPurpose(bob, 1, true);
        vm.startPrank(admin);
        compliance.registerIdentity(alice, original, 250);
        vm.expectRevert();
        bond.recoveryAddress(alice, bob, address(original));
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(bond));
        vm.expectRevert("Compliance: different identity");
        bond.recoveryAddress(alice, bob, address(other));
        assertTrue(compliance.isVerified(alice));
        assertEq(bond.subscriptions(alice), 100);
        bond.recoveryAddress(alice, bob, address(original));
        vm.stopPrank();
        assertEq(compliance.investorCountry(bob), 250);
        assertEq(compliance.recoveredTo(alice), bob);
        assertEq(bond.subscriptions(bob), 100);
    }

    function test_Subscribe_Success() public {
        _subscribe(bond, alice, 100);
        assertEq(bond.subscriptions(alice), 100);
        assertEq(bond.totalSubscribed(), 100);
        assertEq(usdc.balanceOf(address(bond)), 100 * FACE_VALUE);
    }

    function test_Subscribe_MultipleInvestors() public {
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   300);
        assertEq(bond.totalSubscribed(), 800);
        assertEq(usdc.balanceOf(address(bond)), 800 * FACE_VALUE);
    }

    function test_Subscribe_RevertIfNotCompliant() public {
        uint256 cost = 1 * FACE_VALUE;
        usdc.mint(charlie, cost);
        vm.startPrank(charlie);
        usdc.approve(address(bond), cost);
        vm.expectRevert("Bond: not compliant");
        bond.subscribe(1);
        vm.stopPrank();
    }

    function test_Subscribe_RevertAfterSubscriptionEnd() public {
        vm.warp(subscriptionEnd + 1);
        uint256 cost = FACE_VALUE;
        usdc.mint(alice, cost);
        vm.startPrank(alice);
        usdc.approve(address(bond), cost);
        vm.expectRevert("Bond: subscription ended");
        bond.subscribe(1);
        vm.stopPrank();
    }

    function test_Subscribe_RejectsOversubscriptionWithoutPartialFill() public {
        _subscribe(bond, alice, 900);
        // Bob tries 200 but only 100 left
        uint256 cost = 200 * FACE_VALUE;
        usdc.mint(bob, cost);
        vm.startPrank(bob);
        usdc.approve(address(bond), cost);
        vm.expectRevert("Bond: exceeds remaining capacity");
        bond.subscribe(200);
        assertEq(bond.totalSubscribed(), 900);
        assertEq(bond.subscriptions(bob), 0);
        assertEq(usdc.balanceOf(bob), cost);
        bond.subscribe(100);
        assertEq(usdc.balanceOf(bob), 100 * FACE_VALUE);
        vm.expectRevert("Bond: fully subscribed");
        bond.subscribe(1);
        vm.stopPrank();
        assertEq(bond.totalSubscribed(), TOTAL_ISSUANCE);
        assertEq(bond.subscriptions(bob), 100);
    }

    function test_CancelSubscription() public {
        _subscribe(bond, alice, 100);
        uint256 balBefore = usdc.balanceOf(alice);

        vm.prank(alice);
        bond.cancelSubscription();

        assertEq(bond.subscriptions(alice), 0);
        assertEq(bond.totalSubscribed(), 0);
        assertEq(usdc.balanceOf(alice), balBefore + 100 * FACE_VALUE);
    }

    function test_CancelSubscription_RevertIfNone() public {
        vm.prank(alice);
        vm.expectRevert("Bond: no subscription");
        bond.cancelSubscription();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  2. ACTIVATION TESTS
    // ─────────────────────────────────────────────────────────────────────────

    function test_ActivateBond_Success() public {
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   400);
        _activate(bond);

        assertEq(uint8(bond.state()), uint8(CorporateBond.State.ACTIVE));
        // Setup fee deducted from raised amount
        uint256 raised   = 900 * FACE_VALUE;
        uint256 setupFee = raised * SETUP_FEE_BPS / 10_000;
        assertEq(usdc.balanceOf(address(feeCollector)), setupFee);
        assertEq(usdc.balanceOf(issuer), raised - setupFee);
    }

    function test_ActivateBond_RevertIfSoftCapNotReached() public {
        _subscribe(bond, alice, 500); // below 800 soft cap
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        vm.expectRevert("Bond: soft cap not reached");
        bond.activateBond();
    }

    function test_ActivateBond_RevertIfSubscriptionStillOpen() public {
        _subscribe(bond, alice, 900);
        // Don't warp past subscriptionEnd and don't hit hard cap
        vm.prank(admin);
        vm.expectRevert("Bond: subscription still open");
        bond.activateBond();
    }

    function test_ActivateBond_ImmediatelyIfHardCapReached() public {
        // Hard cap = 1000 bonds, trigger activation before subscriptionEnd
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   500);
        // No time warp needed — hard cap triggers immediate eligibility
        vm.prank(admin);
        bond.activateBond();
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.ACTIVE));
    }

    function test_FailBond() public {
        _subscribe(bond, alice, 500); // below soft cap
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        bond.failBond();
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.FAILED));
    }

    function test_FailBond_RevertIfSoftCapReached() public {
        _subscribe(bond, alice, 900);
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        vm.expectRevert("Bond: soft cap reached");
        bond.failBond();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  3. CLAIM ALLOCATION & REFUND
    // ─────────────────────────────────────────────────────────────────────────

    function test_ClaimAllocation() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();

        assertEq(bond.balanceOf(alice), 900);
        assertTrue(bond.allocationClaimed(alice));
    }

    function test_ClaimAllocation_RevertIfAlreadyClaimed() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(alice);
        vm.expectRevert("Bond: already claimed");
        bond.claimAllocation();
    }

    function test_ClaimRefund_AfterFailure() public {
        _subscribe(bond, alice, 100);
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        bond.failBond();

        uint256 balBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        bond.claimRefund();

        assertEq(usdc.balanceOf(alice), balBefore + 100 * FACE_VALUE);
        assertEq(bond.paymentDeposited(alice), 0);
    }

    function test_ClaimRefund_RevertIfNotFailed() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.prank(alice);
        vm.expectRevert("Bond: invalid state");
        bond.claimRefund();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  4. COUPON PAYMENT TESTS
    // ─────────────────────────────────────────────────────────────────────────

    function test_PayCoupon_Success() public {
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   300);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation(); // 500 bonds

        vm.prank(bob);
        bond.claimAllocation(); // 300 bonds

        // Fast-forward to first coupon date
        vm.warp(bond.nextCouponDate());

        uint256 couponAmount = bond.expectedCouponAmount();

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        bond.payCoupon();
        vm.stopPrank();

        assertEq(bond.couponsPaid(), 1);
        assertGt(bond.totalCouponPerToken(), 0);
    }

    function test_PayCoupon_RevertIfNotDue() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();

        uint256 couponAmount = bond.expectedCouponAmount();

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        vm.expectRevert("Bond: coupon not due");
        bond.payCoupon();
        vm.stopPrank();
    }

    function test_ClaimCoupons_ProportionalToHolding() public {
        _subscribe(bond, alice, 600); // 60%
        _subscribe(bond, bob,   200); // 20% (800 total)
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();
        vm.prank(bob);
        bond.claimAllocation();

        vm.warp(bond.nextCouponDate());

        uint256 couponAmount = bond.expectedCouponAmount();
        uint256 platformFee  = couponAmount * COUPON_FEE_BPS / 10_000;
        uint256 netCoupon    = couponAmount - platformFee;

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        bond.payCoupon();
        vm.stopPrank();

        // Alice holds 600/800 = 75% of supply
        uint256 alicePending = bond.pendingCoupons(alice);
        uint256 bobPending   = bond.pendingCoupons(bob);
        // 600 bonds / 800 total → alice gets 75% of net coupon
        assertApproxEqAbs(alicePending, (netCoupon * 600) / 800, 1);
        assertApproxEqAbs(bobPending,   (netCoupon * 200) / 800, 1);
    }

    function test_ClaimCoupons_WithdrawsFunds() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();

        vm.warp(bond.nextCouponDate());

        uint256 couponAmount = bond.expectedCouponAmount();
        uint256 platformFee  = couponAmount * COUPON_FEE_BPS / 10_000;
        uint256 netCoupon    = couponAmount - platformFee;

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        bond.payCoupon();
        vm.stopPrank();

        uint256 balBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        bond.claimCoupons();
        uint256 gained = usdc.balanceOf(alice) - balBefore;

        assertEq(gained, netCoupon); // alice holds 100% of supply
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  5. RETROACTIVE COUPON ON LATE ALLOCATION CLAIM
    // ─────────────────────────────────────────────────────────────────────────

    function test_RetroactiveCoupon_LateClaimGetsProRataCoupons() public {
        // Alice subscribes, bob subscribes.
        // Only alice claims allocation → coupon paid → bob claims allocation late.
        // Bob should receive his pro-rata share without over-promising contract funds.
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   500);
        _activate(bond);

        // Only alice claims at activation
        vm.prank(alice);
        bond.claimAllocation();

        // First coupon paid (only alice in circulation at this point)
        vm.warp(bond.nextCouponDate());
        uint256 couponAmount = bond.expectedCouponAmount();
        uint256 platformFee  = couponAmount * COUPON_FEE_BPS / 10_000;
        uint256 netCoupon    = couponAmount - platformFee;

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        bond.payCoupon();
        vm.stopPrank();

        // Bob claims allocation late (after first coupon was paid)
        vm.prank(bob);
        bond.claimAllocation();

        // Bob should have retroactive credit for his subscribed share since activation
        uint256 bobPending = bond.pendingCoupons(bob);
        // totalCouponPerToken is based on all coupon-eligible bonds (1,000),
        // not only the currently claimed supply.
        assertEq(bobPending, netCoupon / 2);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  6. COUPON ACCRUAL ON TRANSFER
    // ─────────────────────────────────────────────────────────────────────────

    function test_CouponAccrual_OnTransfer() public {
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob,   500);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();
        vm.prank(bob);
        bond.claimAllocation();

        // Pay first coupon
        vm.warp(bond.nextCouponDate());
        uint256 couponAmount = bond.expectedCouponAmount();
        uint256 platformFee  = couponAmount * COUPON_FEE_BPS / 10_000;
        uint256 netCoupon    = couponAmount - platformFee;

        usdc.mint(issuer, couponAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bond), couponAmount);
        bond.payCoupon();
        vm.stopPrank();

        // Alice's pending coupons before transfer: 500/1000 = 50%
        uint256 alicePendingBefore = bond.pendingCoupons(alice);
        assertApproxEqAbs(alicePendingBefore, netCoupon / 2, 1);

        // Alice transfers 200 bonds to bob (compliance: both whitelisted, bond contract whitelisted)
        vm.prank(alice);
        bond.transfer(bob, 200);

        // Alice's pending should have been crystallized before balance changed
        assertApproxEqAbs(bond.pendingCoupons(alice), netCoupon / 2, 1);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  7. MATURITY / BULLET MODE
    // ─────────────────────────────────────────────────────────────────────────

    function test_BulletRepay_AndRedeem() public {
        CorporateBond bulletBond = _deployBond(CorporateBond.PaymentMode.BULLET);

        _subscribe(bulletBond, alice, 900);

        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        bulletBond.activateBond();

        vm.prank(alice);
        bulletBond.claimAllocation();

        // Warp to maturity
        vm.warp(maturityDate + 1);

        uint256 repayAmount = bulletBond.expectedBulletRepayment();

        usdc.mint(issuer, repayAmount);
        vm.startPrank(issuer);
        usdc.approve(address(bulletBond), repayAmount);
        bulletBond.repayBullet();
        vm.stopPrank();

        assertEq(uint8(bulletBond.state()), uint8(CorporateBond.State.MATURED));
        assertGt(bulletBond.redemptionRate(), 0);

        // Alice redeems
        uint256 balBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        bulletBond.redeemBonds(900);

        assertGt(usdc.balanceOf(alice), balBefore);
        assertEq(bulletBond.totalSupply(), 0);
        assertEq(uint8(bulletBond.state()), uint8(CorporateBond.State.CLOSED));
    }

    function test_SignalMaturity() public {
        _subscribe(bond, alice, 900);
        _activate(bond);

        vm.warp(maturityDate + 1);
        bond.signalMaturity(); // anyone can call
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.MATURED));
    }

    function test_SignalMaturity_RevertIfNotMatured() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.expectRevert("Bond: not matured");
        bond.signalMaturity();
    }

    // With no quarterly payments, the final coupon covers the entire term.
    function _repayWithFinalCoupon() internal returns (uint256 netCoupon) {
        uint256 principal = 900 * FACE_VALUE;
        uint256 gross = principal * COUPON_RATE_BPS * (maturityDate - subscriptionEnd) / (10_000 * 365 days);
        assertEq(bond.expectedFinalCouponAmount(), gross);
        uint256 fee = gross * COUPON_FEE_BPS / 10_000;
        uint256 feesBefore = usdc.balanceOf(address(feeCollector));
        usdc.mint(issuer, principal + gross);
        vm.startPrank(issuer);
        usdc.approve(address(bond), principal + gross);
        bond.repayPrincipal();
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(feeCollector)) - feesBefore, fee);
        assertEq(usdc.balanceOf(address(bond)), principal + gross - fee);
        return gross - fee;
    }

    function test_RepayPrincipal_CouponMode() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.warp(maturityDate + 1);

        uint256 netCoupon = _repayWithFinalCoupon();

        assertEq(uint8(bond.state()), uint8(CorporateBond.State.MATURED));

        uint256 balBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        bond.redeemBonds(900);
        assertEq(usdc.balanceOf(alice) - balBefore, 900 * FACE_VALUE + (netCoupon * 1e18 / 900) * 900 / 1e18);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.CLOSED));
    }

    function test_RepayPrincipal_CoversUnclaimedAllocations() public {
        _subscribe(bond, alice, 500);
        _subscribe(bond, bob, 400);
        _activate(bond);

        vm.prank(alice);
        bond.claimAllocation();

        vm.warp(maturityDate + 1);

        uint256 netCoupon = _repayWithFinalCoupon();

        vm.prank(bob);
        bond.claimAllocation();

        uint256 balBefore = usdc.balanceOf(bob);
        vm.prank(bob);
        bond.redeemBonds(400);
        assertEq(usdc.balanceOf(bob) - balBefore, 400 * FACE_VALUE + (netCoupon * 1e18 / 900) * 400 / 1e18);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  8. PARTIAL REDEMPTION
    // ─────────────────────────────────────────────────────────────────────────

    function test_PartialRedemption() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.warp(maturityDate + 1);

        _repayWithFinalCoupon();

        // Redeem 400 first
        vm.prank(alice);
        bond.redeemBonds(400);
        assertEq(bond.balanceOf(alice), 500);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.MATURED)); // still MATURED

        // Redeem remaining 500
        vm.prank(alice);
        bond.redeemBonds(500);
        assertEq(bond.totalSupply(), 0);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.CLOSED));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  9. EARLY BUYBACK
    // ─────────────────────────────────────────────────────────────────────────

    function test_EarlyBuyback() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        // Issuer opens buyback at 950 USDC per bond
        uint256 ratePerBond = 950e6;
        uint256 totalFunds  = 100 * ratePerBond;
        usdc.mint(issuer, totalFunds);
        vm.startPrank(issuer);
        usdc.approve(address(bond), totalFunds);
        bond.openEarlyBuyback(totalFunds, ratePerBond);
        vm.stopPrank();

        assertEq(bond.earlyBuybackPool(), totalFunds);

        uint256 balBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        bond.redeemEarly(50);

        assertEq(usdc.balanceOf(alice) - balBefore, 50 * ratePerBond);
        assertEq(bond.balanceOf(alice), 850);
    }

    function test_EarlyBuyback_RevertIfPoolExhausted() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        uint256 ratePerBond = 950e6;
        uint256 totalFunds  = 10 * ratePerBond; // only 10 bonds worth
        usdc.mint(issuer, totalFunds);
        vm.startPrank(issuer);
        usdc.approve(address(bond), totalFunds);
        bond.openEarlyBuyback(totalFunds, ratePerBond);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert("Bond: pool exhausted");
        bond.redeemEarly(11); // exceeds pool
    }

    function test_EarlyBuyback_RevertIfWalletFrozen() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        uint256 ratePerBond = 950e6;
        uint256 totalFunds = 100 * ratePerBond;
        usdc.mint(issuer, totalFunds);
        vm.startPrank(issuer);
        usdc.approve(address(bond), totalFunds);
        bond.openEarlyBuyback(totalFunds, ratePerBond);
        vm.stopPrank();

        vm.prank(admin);
        bond.setAddressFrozen(alice, true);

        vm.prank(alice);
        vm.expectRevert("Bond: wallet frozen");
        bond.redeemEarly(10);
    }

    function test_EarlyBuyback_RevertIfNotEnabled() public {
        // Create bond without buyback
        CorporateBond.BondTerms memory t = _makeBondTerms(CorporateBond.PaymentMode.COUPON);
        t.earlyBuybackEnabled = false;

        bytes memory initData = abi.encodeCall(
            CorporateBond.initialize,
            ("No Buyback Bond", "NBB", t, SETUP_FEE_BPS, COUPON_FEE_BPS,
             address(compliance), address(feeCollector), admin)
        );
        CorporateBond noBuyback = CorporateBond(address(new ERC1967Proxy(address(impl), initData)));
        vm.startPrank(admin);
        compliance.bindToken(address(noBuyback));
        feeCollector.grantRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), address(noBuyback));
        vm.stopPrank();

        _subscribe(noBuyback, alice, 900);
        vm.warp(subscriptionEnd + 1);
        vm.prank(admin);
        noBuyback.activateBond();

        vm.startPrank(issuer);
        vm.expectRevert("Bond: buyback not enabled");
        noBuyback.openEarlyBuyback(1000e6, 950e6);
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  10. COMPLIANCE / SECURITY TOKEN
    // ─────────────────────────────────────────────────────────────────────────

    function test_Transfer_RevertIfRecipientNotCompliant() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(alice);
        vm.expectRevert("Bond: recipient not compliant");
        bond.transfer(charlie, 10);
    }

    function test_Transfer_RevertIfSenderBlacklisted() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(admin);
        compliance.blacklist(alice, "AML flag");

        vm.prank(alice);
        vm.expectRevert("Bond: sender not compliant");
        bond.transfer(bob, 10);
    }

    function test_Transfer_Success_BothCompliant() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(alice);
        bond.transfer(bob, 50);
        assertEq(bond.balanceOf(bob), 50);
        assertEq(bond.balanceOf(alice), 850);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  11. PAUSE
    // ─────────────────────────────────────────────────────────────────────────

    function test_Pause_BlocksSubscription() public {
        vm.prank(admin);
        bond.pause();

        uint256 cost = FACE_VALUE;
        usdc.mint(alice, cost);
        vm.startPrank(alice);
        usdc.approve(address(bond), cost);
        vm.expectRevert();
        bond.subscribe(1);
        vm.stopPrank();
    }

    function test_Unpause_RestoresSubscription() public {
        vm.prank(admin);
        bond.pause();
        vm.prank(admin);
        bond.unpause();

        _subscribe(bond, alice, 1);
        assertEq(bond.subscriptions(alice), 1);
    }

    // ---------------------------------------------------------------------
    //  12. ERC-3643 STANDARD SURFACE
    // ---------------------------------------------------------------------

    function test_ERC3643_WiringAndMetadata() public view {
        assertEq(address(bond.identityRegistry()), address(compliance));
        assertEq(address(bond.compliance()), address(compliance));
        assertEq(bond.version(), "1.1.0-erc3643");
        assertEq(bond.name(), "Bondary Test Bond");
        assertEq(bond.symbol(), "BTB");
    }

    function test_ERC3643_FreezeBlocksRegularTransfer() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(admin);
        bond.setAddressFrozen(alice, true);

        vm.prank(alice);
        vm.expectRevert("Bond: wallet frozen");
        bond.transfer(bob, 10);
    }

    function test_ERC3643_PartialFreezeBlocksOnlyFrozenAmount() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.prank(admin);
        bond.freezePartialTokens(alice, 800);

        vm.prank(alice);
        vm.expectRevert("Bond: insufficient free balance");
        bond.transfer(bob, 200);

        vm.prank(alice);
        bond.transfer(bob, 100);
        assertEq(bond.balanceOf(bob), 100);
    }

    function test_ERC3643_ForcedTransferByAgentBypassesFreeze() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.startPrank(admin);
        bond.setAddressFrozen(alice, true);
        bond.freezePartialTokens(alice, 900);
        bond.forcedTransfer(alice, bob, 200);
        vm.stopPrank();

        assertEq(bond.balanceOf(alice), 700);
        assertEq(bond.balanceOf(bob), 200);
        assertEq(bond.getFrozenTokens(alice), 700);
    }

    function test_ERC3643_BatchMintAndBurnByAgent() public {
        address[] memory recipients = new address[](2);
        recipients[0] = alice;
        recipients[1] = bob;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10;
        amounts[1] = 20;

        vm.prank(admin);
        bond.batchMint(recipients, amounts);
        assertEq(bond.balanceOf(alice), 10);
        assertEq(bond.balanceOf(bob), 20);

        vm.prank(admin);
        bond.batchBurn(recipients, amounts);
        assertEq(bond.balanceOf(alice), 0);
        assertEq(bond.balanceOf(bob), 0);
    }

    function _recover(address lost, address destination) internal {
        MockIdentity identity = new MockIdentity();
        identity.setKeyPurpose(destination, 1, true);
        vm.startPrank(admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(bond));
        bond.recoveryAddress(lost, destination, address(identity));
        vm.stopPrank();
    }

    function _claim(address holder) internal {
        vm.prank(holder);
        bond.claimAllocation();
    }

    function _coupon() internal {
        vm.warp(bond.nextCouponDate());
        vm.startPrank(issuer);
        usdc.approve(address(bond), bond.expectedCouponAmount());
        bond.payCoupon();
        vm.stopPrank();
    }

    function test_recoveryMergesUnclaimedAllocations() public {
        _subscribe(bond, alice, 600);
        _subscribe(bond, bob, 300);
        _activate(bond);
        _recover(alice, bob);
        assertEq(bond.paymentDeposited(alice), 0);
        assertEq(bond.paymentDeposited(bob), 900 * FACE_VALUE);
        assertEq(bond.totalSubscribed(), 900);
        vm.prank(alice);
        vm.expectRevert("Bond: no allocation");
        bond.claimAllocation();
        _claim(bob);
        assertEq(bond.totalSupply(), 900);
        assertEq(bond.couponEligibleSupply(), 900);
    }

    function test_recoveryDoesNotRemintClaimedDestination() public {
        _subscribe(bond, alice, 600);
        _subscribe(bond, bob, 300);
        _activate(bond);
        _claim(bob);
        _coupon();
        _recover(alice, bob);
        assertEq(bond.subscriptions(bob), 600);
        _claim(bob);
        assertEq(bond.balanceOf(bob), 900);
        assertEq(bond.pendingCoupons(bob), 900 * bond.totalCouponPerToken() / bond.PRECISION());
        vm.prank(bob);
        vm.expectRevert("Bond: already claimed");
        bond.claimAllocation();
    }

    function test_failedPremintCannotMoveAndCanBeCancelledLate() public {
        _subscribe(bond, alice, 5);
        vm.prank(admin);
        bond.mint(alice, 10);
        vm.warp(subscriptionEnd);
        vm.prank(admin);
        bond.failBond();
        vm.startPrank(alice);
        vm.expectRevert(bytes4(keccak256("FailedIssue()")));
        bond.transfer(bob, 1);
        vm.expectRevert();
        bond.burn(alice, 10);
        bond.claimRefund();
        vm.stopPrank();
        vm.warp(bond.getTerms().maturityDate + 1);
        vm.startPrank(admin);
        vm.expectRevert(bytes4(keccak256("FailedIssue()")));
        bond.forcedTransfer(alice, bob, 1);
        bond.burn(alice, 10);
        vm.stopPrank();
        assertEq(bond.totalSupply(), 0);
        assertEq(bond.couponEligibleSupply(), 0);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.FAILED));
    }

    function test_failedRecoveryCancelsPremintAndKeepsRefund() public {
        _subscribe(bond, alice, 5);
        vm.prank(admin);
        bond.mint(alice, 10);
        vm.warp(subscriptionEnd);
        vm.prank(admin);
        bond.failBond();
        _recover(alice, bob);
        assertEq(bond.totalSupply(), 0);
        vm.prank(bob);
        bond.claimRefund();
        assertEq(usdc.balanceOf(bob), 5 * FACE_VALUE);
    }

    function test_recoverClosedFractionsBeforeRanking() public {
        _subscribe(bond, alice, 601);
        _subscribe(bond, bob, 300);
        _activate(bond);
        _claim(alice);
        _claim(bob);
        _coupon();
        vm.startPrank(admin);
        bond.burn(alice, 601);
        bond.burn(bob, 300);
        vm.stopPrank();
        assertGt(bond.unallocatedCouponUnits(), 0);
        uint256 due = bond.pendingCoupons(alice) + bond.pendingCoupons(bob) + bond.unallocatedCouponUnits();
        _recover(alice, bob);
        bond.settleCouponRounding(64);
        assertEq(bond.pendingCoupons(alice), 0);
        assertEq(bond.pendingCoupons(bob), due);
        assertEq(bond.unallocatedCouponUnits(), 0);
    }

    function test_recoveryMovesFailedRefundOnlyOnce() public {
        _subscribe(bond, alice, 5);
        vm.warp(subscriptionEnd);
        vm.prank(admin);
        bond.failBond();
        _recover(alice, bob);
        vm.prank(bob);
        bond.claimRefund();
        assertEq(usdc.balanceOf(bob), 5 * FACE_VALUE);
        vm.prank(alice);
        vm.expectRevert("Bond: no payment");
        bond.claimRefund();
    }

    function test_recoveryAfterSellingAllBonds() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        _claim(alice);
        _coupon();
        vm.prank(alice);
        bond.transfer(bob, 900);
        uint256 owed = bond.pendingCoupons(alice);
        assertGt(owed, 0);
        _recover(alice, charlie);
        assertEq(bond.balanceOf(charlie), 0);
        assertEq(bond.balanceOf(bob), 900);
        assertEq(bond.pendingCoupons(alice), 0);
        vm.prank(charlie);
        bond.claimCoupons();
        assertEq(usdc.balanceOf(charlie), owed);
    }

    function test_fullBuybackClosesOnlyAfterRemainingAllocationAndSettles() public {
        _subscribe(bond, alice, 600);
        _subscribe(bond, bob, 300);
        _activate(bond);
        _claim(alice);
        _coupon();
        usdc.mint(issuer, 901 * FACE_VALUE);
        vm.startPrank(issuer);
        usdc.approve(address(bond), 901 * FACE_VALUE);
        bond.openEarlyBuyback(901 * FACE_VALUE, FACE_VALUE);
        vm.stopPrank();
        vm.prank(alice);
        bond.redeemEarly(600);
        assertEq(bond.totalSupply(), 0);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.ACTIVE));
        _claim(bob);
        vm.prank(bob);
        bond.redeemEarly(300);
        assertEq(uint8(bond.state()), uint8(CorporateBond.State.CLOSED));
        vm.prank(issuer);
        bond.withdrawEarlyBuybackPool();
        bond.settleCouponRounding(64);
        vm.prank(alice);
        bond.claimCoupons();
        vm.prank(bob);
        bond.claimCoupons();
        assertEq(usdc.balanceOf(address(bond)), 0);
    }

    function testFuzz_bulletSplitConservesAllFunds(uint16 raw) public {
        bond = _deployBond(CorporateBond.PaymentMode.BULLET);
        _subscribe(bond, alice, 601);
        _subscribe(bond, bob, 300);
        _activate(bond);
        _claim(alice);
        _claim(bob);
        vm.warp(maturityDate);
        uint256 gross = bond.expectedBulletRepayment();
        usdc.mint(issuer, gross);
        vm.startPrank(issuer);
        usdc.approve(address(bond), gross);
        bond.repayBullet();
        vm.stopPrank();
        uint256 funded = usdc.balanceOf(address(bond));
        uint256 first = bound(raw, 1, 600);
        vm.startPrank(alice);
        bond.redeemBonds(first);
        bond.redeemBonds(601 - first);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 601 * bond.redemptionRate() / bond.PRECISION());
        vm.prank(bob);
        bond.redeemBonds(300);
        bond.settleCouponRounding(64);
        if (bond.pendingCoupons(alice) > 0) {
            vm.prank(alice);
            bond.claimCoupons();
        }
        if (bond.pendingCoupons(bob) > 0) {
            vm.prank(bob);
            bond.claimCoupons();
        }
        assertEq(usdc.balanceOf(alice) + usdc.balanceOf(bob), funded);
        assertEq(usdc.balanceOf(address(bond)), 0);
        assertEq(bond.unallocatedCouponUnits(), 0);
    }

    function test_transferFeeCannotCreateUnderfundedSubscription() public {
        TaxedPayment token = new TaxedPayment();
        usdc = token;
        bond = _deployBond(CorporateBond.PaymentMode.COUPON);
        token.setTax(true);
        token.mint(alice, FACE_VALUE);
        vm.startPrank(alice);
        token.approve(address(bond), FACE_VALUE);
        vm.expectRevert(BondStorage.InexactPayment.selector);
        bond.subscribe(1);
        vm.stopPrank();
        assertEq(bond.totalSubscribed(), 0);
        assertEq(token.balanceOf(alice), FACE_VALUE);
        assertEq(token.balanceOf(address(bond)), 0);
    }

    function test_taxedRefundRevertsAndPreservesDebt() public {
        TaxedPayment token = new TaxedPayment();
        usdc = token;
        bond = _deployBond(CorporateBond.PaymentMode.COUPON);
        _subscribe(bond, alice, 1);
        vm.warp(subscriptionEnd);
        vm.prank(admin);
        bond.failBond();
        token.setTax(true);
        vm.prank(alice);
        vm.expectRevert(BondStorage.InexactPayment.selector);
        bond.claimRefund();
        assertEq(bond.paymentDeposited(alice), FACE_VALUE);
        token.setTax(false);
        vm.prank(alice);
        bond.claimRefund();
        assertEq(token.balanceOf(alice), FACE_VALUE);
    }

    function test_ERC3643_RecoveryAddressMovesBalanceAndIdentity() public {
        address newAliceWallet = makeAddr("newAliceWallet");
        MockIdentity identity = new MockIdentity();
        identity.setKeyPurpose(newAliceWallet, 1, true);

        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        vm.startPrank(admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(bond));
        bond.recoveryAddress(alice, newAliceWallet, address(identity));
        vm.stopPrank();

        assertEq(bond.balanceOf(alice), 0);
        assertEq(bond.balanceOf(newAliceWallet), 900);
        assertFalse(compliance.contains(alice));
        assertTrue(compliance.contains(newAliceWallet));
        assertEq(address(compliance.identity(newAliceWallet)), address(identity));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  12. VIEW FUNCTIONS
    // ─────────────────────────────────────────────────────────────────────────

    function test_Decimals_IsZero() public view {
        assertEq(bond.decimals(), 0);
    }

    function test_ExpectedCouponAmount() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();

        uint256 expected = bond.expectedCouponAmount();
        // 900 bonds × 1000e6 × 800 BPS × 90 days / (10000 × 365 days)
        uint256 manual = (900 * FACE_VALUE * COUPON_RATE_BPS * COUPON_FREQ)
            / (10_000 * 365 days);
        assertEq(expected, manual);
    }

    function test_GetTerms() public view {
        CorporateBond.BondTerms memory t = bond.getTerms();
        assertEq(t.faceValue,     FACE_VALUE);
        assertEq(t.totalIssuance, TOTAL_ISSUANCE);
        assertEq(t.softCap,       SOFT_CAP);
        assertEq(t.issuer,        issuer);
    }

    function test_AgentMintsReserveCapacityAcrossActivation() public {
        _subscribe(bond, alice, 900);
        vm.startPrank(admin);
        vm.expectRevert("Bond: exceeds remaining capacity");
        bond.mint(bob, 101);
        bond.mint(bob, 100);
        vm.stopPrank();
        assertEq(bond.remainingAgentMintCap(), 0);
        vm.prank(alice);
        vm.expectRevert("Bond: fully subscribed");
        bond.subscribe(1);
        _activate(bond);
        assertEq(bond.couponEligibleSupply(), 1_000);
        assertEq(bond.remainingAgentMintCap(), 0);
        vm.prank(admin);
        vm.expectRevert("Bond: exceeds remaining capacity");
        bond.mint(bob, 1);
        vm.prank(alice);
        bond.claimAllocation();
        assertEq(bond.totalSupply(), bond.couponEligibleSupply());
    }

    function test_LateActivationDoesNotShortenCouponTerm() public {
        _subscribe(bond, alice, 900);
        vm.warp(subscriptionEnd + 10 days);
        vm.prank(admin);
        bond.activateBond();
        assertEq(bond.nextCouponDate(), subscriptionEnd + COUPON_FREQ);
        vm.startPrank(issuer);
        usdc.approve(address(bond), type(uint256).max);
        for (uint256 i; i < 3; ++i) {
            vm.warp(bond.nextCouponDate());
            bond.payCoupon();
        }
        // The fourth 90-day period would end two days beyond maturity.
        vm.warp(bond.nextCouponDate());
        vm.expectRevert("Bond: coupon not due");
        bond.payCoupon();
        vm.stopPrank();
        uint256 interest = 900 * FACE_VALUE * COUPON_RATE_BPS * 88 days / (10_000 * 365 days);
        assertEq(bond.expectedFinalCouponAmount(), interest);
    }

    function test_MaturedTransferDoesNotMoveAccruedCoupons() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();
        vm.warp(maturityDate);
        _repayWithFinalCoupon();
        uint256 accrued = bond.pendingCoupons(alice);
        assertGt(accrued, 0);
        vm.prank(alice);
        bond.transfer(bob, 900);
        assertEq(bond.pendingCoupons(bob), 0);
        assertEq(bond.pendingCoupons(alice), accrued);
        vm.prank(bob);
        bond.redeemBonds(900);
        assertEq(usdc.balanceOf(bob), 900 * FACE_VALUE);
        vm.prank(alice);
        bond.claimCoupons();
        assertEq(usdc.balanceOf(alice), accrued);
    }

    function test_MaturedRedemptionRespectsComplianceAndFreeze() public {
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();
        vm.warp(maturityDate);
        _repayWithFinalCoupon();
        vm.prank(admin);
        bond.setAddressFrozen(alice, true);
        vm.prank(alice);
        vm.expectRevert("Bond: wallet frozen");
        bond.redeemBonds(1);
        vm.startPrank(admin);
        bond.setAddressFrozen(alice, false);
        compliance.blacklist(alice, "review");
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert("Bond: holder not compliant");
        bond.redeemBonds(1);
        assertEq(bond.balanceOf(alice), 900);
    }

    function test_RecoveryPreservesAccruedCouponRights() public {
        MockIdentity identity = new MockIdentity();
        identity.setKeyPurpose(bob, 1, true);
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();
        vm.warp(bond.nextCouponDate());
        vm.startPrank(issuer);
        usdc.approve(address(bond), bond.expectedCouponAmount());
        bond.payCoupon();
        vm.stopPrank();
        uint256 accrued = bond.pendingCoupons(alice);
        vm.startPrank(admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(bond));
        bond.recoveryAddress(alice, bob, address(identity));
        vm.stopPrank();
        assertEq(bond.pendingCoupons(alice), 0);
        assertEq(bond.pendingCoupons(bob), accrued);
        vm.prank(bob);
        bond.claimCoupons();
        assertEq(usdc.balanceOf(bob), accrued);
    }

    function testFuzz_RecordDateBeforeLateFunding(uint16 raw) public {
        uint256 moved = bound(raw, 1, 900);
        _subscribe(bond, alice, 900);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();
        vm.warp(maturityDate);
        vm.prank(alice);
        bond.transfer(bob, moved);
        vm.prank(admin);
        vm.expectRevert("Bond: already matured");
        bond.burn(bob, 1);
        uint256 net = _repayWithFinalCoupon();
        assertEq(bond.pendingCoupons(bob), 0);
        assertEq(bond.pendingCoupons(alice), (net * 1e18 / 900) * 900 / 1e18);
        vm.prank(bob);
        bond.redeemBonds(moved);
        if (moved < 900) {
            vm.prank(alice);
            bond.redeemBonds(900 - moved);
        }
        bond.settleCouponRounding(64);
        if (bond.pendingCoupons(alice) > 0) {
            vm.prank(alice);
            bond.claimCoupons();
        }
        assertEq(usdc.balanceOf(alice), (900 - moved) * FACE_VALUE + net);
        assertEq(usdc.balanceOf(address(bond)), 0);
    }

    function test_RecordDateForcedTransferAndReservedAllocation() public {
        _subscribe(bond, alice, 800);
        _subscribe(bond, bob, 100);
        _activate(bond);
        vm.prank(alice);
        bond.claimAllocation();
        vm.warp(maturityDate);
        vm.prank(admin);
        bond.forcedTransfer(alice, bob, 200);
        vm.prank(bob);
        bond.claimAllocation();
        _repayWithFinalCoupon();
        assertEq(bond.pendingCoupons(bob), 100 * bond.totalCouponPerToken() / 1e18);
        assertEq(bond.pendingCoupons(alice), 800 * bond.totalCouponPerToken() / 1e18);
    }

    function testFuzz_PreissueReconcilesThroughBurnAndActivation(uint16 raw) public {
        uint256 pre = bound(raw, 1, 199);
        vm.startPrank(admin);
        bond.mint(bob, pre + 1);
        bond.burn(bob, 1);
        vm.stopPrank();
        _subscribe(bond, alice, 1000 - pre);
        vm.prank(admin);
        bond.activateBond();
        assertEq(bond.issueDate(), subscriptionEnd);
        assertEq(bond.nextCouponDate(), subscriptionEnd + COUPON_FREQ);
        assertEq(bond.couponEligibleSupply(), bond.totalSupply() + bond.subscriptions(alice));
        vm.prank(alice);
        bond.claimAllocation();
        assertEq(bond.couponEligibleSupply(), bond.totalSupply());
        assertEq(bond.totalSupply(), 1000);
    }
}

contract TaxedPayment is ERC20Mock {
    bool private taxed;
    function setTax(bool enabled) external { taxed = enabled; }

    function _update(address from, address to, uint256 value) internal override {
        if (taxed && from != address(0) && to != address(0) && value > 0) {
            super._update(from, address(0), 1);
            --value;
        }
        super._update(from, to, value);
    }
}
