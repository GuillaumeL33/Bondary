// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {CorporateBond} from "../src/CorporateBond.sol";
import {BondaryDeployment} from "../src/BondaryDeployment.sol";
import {BondFactory} from "../src/BondFactory.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";

contract CouponSettlementTest is Test {
    BondaryDeployment stack;
    CorporateBond bond;
    MockUSDC usd;
    address issuer = makeAddr("issuer");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 constant UNIT = 1e6;
    uint256 close;


    function setUp() public {

        address impl = deployCode("CorporateBond.sol:CorporateBond");
        stack = BondaryDeployment(deployCode("BondaryDeployment.sol:BondaryDeployment", abi.encode(address(this), impl, true)));
        stack.compliance().whitelist(issuer);
        usd = new MockUSDC();
        stack.factory().setPaymentTokenAllowed(address(usd), true);
        close = block.timestamp + 30 minutes;
    }

    function test_paymentAssetAuthorizationOnlyAffectsNewIssues() public {
        issue(100, 1 days);
        stack.factory().setPaymentTokenAllowed(address(usd), false);
        subscribe(alice, 10);
        vm.prank(alice);
        bond.cancelSubscription();
        assertEq(usd.balanceOf(alice), 10 * UNIT);
        CorporateBond.BondTerms memory terms = bond.getTerms();
        BondFactory factory = stack.factory();
        vm.expectRevert("BondFactory: payment token not allowed");
        factory.createBond("Blocked", "NO", terms, 0, 0, address(this));
    }

    function issue(uint256 size, uint256 interval) internal {
        CorporateBond.BondTerms memory terms = CorporateBond.BondTerms({
            faceValue: UNIT, totalIssuance: size, softCap: size, issuancePrice: UNIT,
            minInvestment: UNIT, couponRate: 1400, maturityDate: close + 2 days,
            couponFrequency: interval, paymentMode: CorporateBond.PaymentMode.COUPON,
            earlyBuybackEnabled: false, subscriptionEnd: close, paymentToken: address(usd), issuer: issuer
        });
        bond = CorporateBond(stack.factory().createBond("Solar Industrie (Demo)", "SOLAR2D", terms, 0, 0, address(this)));
        usd.mint(issuer, 10 * UNIT);
        vm.prank(issuer);
        usd.approve(address(bond), (size + 10) * UNIT);
    }

    function subscribe(address account, uint256 quantity) internal {
        stack.compliance().whitelist(account);
        usd.mint(account, quantity * UNIT);
        vm.startPrank(account);
        usd.approve(address(bond), quantity * UNIT);
        bond.subscribe(quantity);
        vm.stopPrank();
    }

    function openSolar(uint256 interval) internal {
        issue(1000, interval);
        subscribe(alice, 600);
        subscribe(bob, 400);
        bond.activateBond();
        vm.prank(alice);
        bond.claimAllocation();
        vm.prank(bob);
        bond.claimAllocation();
    }

    function repay() internal {
        vm.warp(close + 2 days);
        vm.prank(issuer);
        bond.repayPrincipal();
    }

    function redeem(address holder, uint256 quantity) internal returns (uint256 interest) {
        uint256 beforeBalance = usd.balanceOf(holder);
        vm.prank(holder);
        bond.redeemBonds(quantity);
        return usd.balanceOf(holder) - beforeBalance - quantity * UNIT;
    }

    function checkClosed(uint256 paid, uint256 funded) internal view {
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.CLOSED));
        assertEq(bond.totalSupply(), 0);
        uint256 remaining = usd.balanceOf(address(bond));
        assertEq(paid + remaining, funded);
        assertEq(remaining, 0, "undistributed coupon");
    }

    function extra(address holder) internal returns (uint256) {
        uint256 beforeBalance = usd.balanceOf(holder);
        if (bond.pendingCoupons(holder) != 0) {
            vm.prank(holder);
            bond.claimCoupons();
        }
        return usd.balanceOf(holder) - beforeBalance;
    }

    function solar(bool reverse) internal {
        openSolar(2 days);
        repay();
        uint256 first = reverse ? redeem(bob, 400) : redeem(alice, 600);
        uint256 second = reverse ? redeem(alice, 600) : redeem(bob, 400);
        // 767123 micro-USDC split 60/40 gives remainders 0.8 and 0.2.
        bond.settleCouponRounding(1);
        bond.settleCouponRounding(64);
        bond.settleCouponRounding(64);
        uint256 bonus = extra(alice);
        assertEq((reverse ? second : first) + bonus, 460274);
        assertEq(reverse ? first : second, 306849);
        checkClosed(first + second + bonus, 767123);
    }

    function test_SolarAliceFirst() public { solar(false); }
    function test_SolarBobFirst() public { solar(true); }

    function firstCoupon() internal {
        openSolar(1 days);
        vm.warp(close + 1 days);
        vm.prank(issuer);
        bond.payCoupon();
        assertEq(bond.pendingCoupons(alice), 230136);
    }

    function test_CarryFractionAcrossClaims() public {
        firstCoupon();
        vm.prank(alice);
        bond.claimCoupons();
        assertEq(usd.balanceOf(alice), 230136);
        repay();
        uint256 aliceTotal = 230136 + redeem(alice, 600);
        uint256 bobTotal = redeem(bob, 400);
        assertEq(aliceTotal, 460273);
        bond.settleCouponRounding(64);
        bobTotal += extra(bob);
        assertEq(bobTotal, 306849);
        checkClosed(aliceTotal + bobTotal, 2 * 383561);
    }

    function test_SellerCanClaimAfterClosure() public {
        firstCoupon();
        address buyer = makeAddr("buyer");
        stack.compliance().whitelist(buyer);
        address market = address(stack.marketplace());
        vm.startPrank(alice);
        bond.approve(market, 600);
        uint256 order = stack.marketplace().createSellOrder(address(bond), 600, UNIT);
        vm.stopPrank();
        usd.mint(buyer, 600 * UNIT);
        vm.startPrank(buyer);
        usd.approve(market, 600 * UNIT);
        stack.marketplace().fillOrder(order);
        vm.stopPrank();
        assertEq(bond.balanceOf(alice), 0);
        assertEq(bond.pendingCoupons(buyer), 0);
        repay();
        uint256 paid = redeem(buyer, 600) + redeem(bob, 400);
        assertEq(uint256(bond.state()), uint256(CorporateBond.State.CLOSED));
        bond.settleCouponRounding(64);
        paid += extra(buyer) + extra(bob);
        uint256 beforeBalance = usd.balanceOf(alice);
        vm.prank(alice);
        bond.claimCoupons();
        uint256 sellerCoupon = usd.balanceOf(alice) - beforeBalance;
        assertGe(sellerCoupon, 230136);
        assertLe(sellerCoupon, 230137);
        checkClosed(paid + sellerCoupon, 2 * 383561);
    }

    function test_TwoThousandEqualHolders() public {
        issue(2000, 2 days);
        for (uint160 i = 0; i < 2000; i++) subscribe(address(100000 + i), 1);
        bond.activateBond();
        repay();
        uint256 paid;
        for (uint160 i = 0; i < 2000; i++) {
            address holder = address(100000 + i);
            vm.prank(holder);
            bond.claimAllocation();
            uint256 coupon = redeem(holder, 1);
            assertEq(coupon, 767);
            paid += coupon;
        }
        for (uint256 batch; batch < 36; ++batch) bond.settleCouponRounding(64);
        for (uint160 i; i < 2000; ++i) {
            uint256 coupon = extra(address(100000 + i));
            assertEq(coupon, i < 246 ? 1 : 0);
            paid += coupon;
        }
        checkClosed(paid, 1534246);
    }
}
