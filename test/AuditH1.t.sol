// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {DefaultMigration} from "../src/DefaultMigration.sol";
import {CorporateBond} from "../src/CorporateBond.sol";
import {BondFactory} from "../src/BondFactory.sol";
import {ComplianceManager} from "../src/ComplianceManager.sol";
import {BondaryFeeCollector} from "../src/BondaryFeeCollector.sol";
import {IIdentity} from "../src/interfaces/IERC3643.sol";

contract MockToken is ERC20 {
    constructor() ERC20("Mock", "MCK") {
        _mint(msg.sender, 10_000_000_000 * 1e6);
    }
    function decimals() public pure override returns (uint8) {
        return 6;
    }
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Stub ONCHAINID with a single management key (purpose 1) for `owner`.
contract IdentityStub is IIdentity {
    address public owner;
    constructor(address _owner) { owner = _owner; }
    function keyHasPurpose(bytes32 key, uint256 purpose) external view returns (bool) {
        return purpose == 1 && key == keccak256(abi.encode(owner));
    }
}

/// @dev Stub that deliberately doesn't implement keyHasPurpose for negative tests.
contract BadIdentity {
    function ping() external pure returns (uint256) { return 1; }
}

/**
 * @title AuditH1
 * @notice Tests for the H1 audit fixes (S-01 .. S-06).
 */
contract AuditH1Test is Test {
    BondFactory factory;
    CorporateBond impl;
    ComplianceManager compliance;
    BondaryFeeCollector feeCollector;
    MockToken usdc;

    address admin   = makeAddr("admin");
    address issuer  = makeAddr("issuer");
    address alice   = makeAddr("alice");
    address bob     = makeAddr("bob");

    uint256 constant FACE_VALUE       = 1e6;        // 1 USDC
    uint256 constant TOTAL_ISSUANCE   = 100_000;    // 100k bonds
    uint256 constant SOFT_CAP         = 10_000;
    uint256 constant ISSUANCE_PRICE   = 1e6;
    uint256 constant MIN_INVESTMENT   = 100e6;      // 100 USDC
    uint256 constant COUPON_RATE_BPS  = 500;        // 5%
    uint256 constant COUPON_FREQUENCY = 90 days;

    function setUp() public {
        vm.startPrank(admin);
        usdc         = new MockToken();
        compliance   = new ComplianceManager(admin);
        feeCollector = new BondaryFeeCollector(admin);
        impl         = new CorporateBond();
        factory      = new BondFactory(admin, address(impl), address(compliance), address(feeCollector));

        // Roles plumbing (cf Deploy.s.sol)
        feeCollector.grantRole(feeCollector.DEFAULT_ADMIN_ROLE(), address(factory));
        factory.setPaymentTokenAllowed(address(usdc), true);
        compliance.grantRole(compliance.COMPLIANCE_ADMIN_ROLE(), address(factory));

        // Whitelist actors
        compliance.whitelist(issuer);
        compliance.whitelist(alice);
        compliance.whitelist(bob);
        compliance.whitelist(admin);

        vm.stopPrank();
    }

    function _newBond(CorporateBond.PaymentMode mode) internal returns (CorporateBond) {
        CorporateBond.BondTerms memory t = CorporateBond.BondTerms({
            faceValue:           FACE_VALUE,
            totalIssuance:       TOTAL_ISSUANCE,
            softCap:             SOFT_CAP,
            issuancePrice:       ISSUANCE_PRICE,
            minInvestment:       MIN_INVESTMENT,
            couponRate:          COUPON_RATE_BPS,
            maturityDate:        block.timestamp + 365 days,
            couponFrequency:     COUPON_FREQUENCY,
            paymentMode:         mode,
            earlyBuybackEnabled: false,
            subscriptionEnd:     block.timestamp + 30 days,
            paymentToken:        address(usdc),
            issuer:              issuer
        });
        vm.prank(admin);
        address bond = factory.createBond("Test Bond", "TBND", t, 100, 50, admin);
        return CorporateBond(bond);
    }

    function _activate(CorporateBond bond) internal {
        usdc.mint(alice, 50_000e6);
        vm.startPrank(alice);
        usdc.approve(address(bond), 50_000e6);
        bond.subscribe(50_000);
        vm.stopPrank();

        vm.warp(block.timestamp + 31 days);
        vm.prank(admin);
        bond.activateBond();

        vm.prank(alice);
        bond.claimAllocation();
    }

    // ---- S-01 : repayPrincipal pays the stub coupon ------------------------

    function test_S01_StubCouponPaidOnRepayPrincipal() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        vm.warp(block.timestamp + COUPON_FREQUENCY);
        usdc.mint(issuer, 100_000e6);
        vm.startPrank(issuer);
        usdc.approve(address(bond), 100_000e6);
        bond.payCoupon();
        vm.stopPrank();

        uint256 alicePendingBefore = bond.pendingCoupons(alice);
        assertGt(alicePendingBefore, 0, "first coupon should accrue to alice");

        vm.warp(bond.getTerms().maturityDate + 1 days);
        vm.prank(admin);
        bond.signalMaturity();

        uint256 stubExpected = bond.expectedFinalCouponAmount();
        assertGt(stubExpected, 0, "stub should be > 0");

        vm.startPrank(issuer);
        usdc.approve(address(bond), 1_000_000e6);
        bond.repayPrincipal();
        vm.stopPrank();

        assertTrue(bond.finalCouponPaid(), "finalCouponPaid flag should be set");
        uint256 alicePendingAfter = bond.pendingCoupons(alice);
        assertGt(alicePendingAfter, alicePendingBefore, "stub coupon should accrue to alice");
    }

    function test_S01_RepayPrincipalIdempotent() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        vm.warp(bond.getTerms().maturityDate + 1 days);
        vm.prank(admin);
        bond.signalMaturity();

        usdc.mint(issuer, 1_000_000e6);
        vm.startPrank(issuer);
        usdc.approve(address(bond), 1_000_000e6);
        bond.repayPrincipal();
        vm.stopPrank();

        assertTrue(bond.finalCouponPaid());

        vm.expectRevert("Bond: already repaid");
        vm.prank(issuer);
        bond.repayPrincipal();
    }

    // ---- S-02 : agent mint cap ---------------------------------------------

    function test_S02_AgentMintCappedInActive() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        // Cap = 1% of 100,000 = 1,000 bonds per 24h.
        uint256 cap = bond.remainingAgentMintCap();
        assertEq(cap, 1_000, "cap should be 1% of totalIssuance");

        vm.prank(admin);
        bond.mint(bob, 1_000);

        vm.expectRevert("Bond: agent mint cap exceeded");
        vm.prank(admin);
        bond.mint(bob, 1);

        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(admin);
        bond.mint(bob, 1_000);
        assertEq(bond.balanceOf(bob), 2_000);
    }

    function test_S02_AgentMintNotCappedInSubscription() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);

        vm.prank(admin);
        bond.mint(bob, 50_000);
        assertEq(bond.balanceOf(bob), 50_000);
    }

    // ---- S-03 : emergency redemption rate timelock 7d ----------------------

    function test_S03_EmergencyRateRequiresGracePeriod() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        vm.warp(bond.getTerms().maturityDate + 1 days);
        vm.prank(admin);
        bond.signalMaturity();

        vm.expectRevert("Bond: grace period not expired");
        vm.prank(admin);
        bond.proposeEmergencyRedemptionRate(FACE_VALUE * 1e18 / 2);
    }

    function test_S03_EmergencyRateTimelockEnforced() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        vm.warp(bond.getTerms().maturityDate + 31 days);
        vm.prank(admin);
        bond.signalMaturity();

        vm.prank(admin);
        bond.proposeEmergencyRedemptionRate(FACE_VALUE * 1e18 / 2);

        vm.expectRevert("Bond: timelocked");
        vm.prank(admin);
        bond.executeEmergencyRedemptionRate();

        vm.warp(block.timestamp + 7 days + 1);
        vm.startPrank(admin);
        uint256 deposit = 50_000 * FACE_VALUE / 2;
        vm.expectRevert(abi.encodeWithSelector(
            IERC20Errors.ERC20InsufficientAllowance.selector, address(bond), 0, deposit
        ));
        bond.executeEmergencyRedemptionRate();
        usdc.approve(address(bond), deposit);
        bond.executeEmergencyRedemptionRate();
        vm.stopPrank();
        assertEq(bond.redemptionRate(), FACE_VALUE * 1e18 / 2);
        assertEq(usdc.balanceOf(address(bond)), deposit);
        vm.prank(alice);
        bond.redeemBonds(50_000);
        assertEq(usdc.balanceOf(alice), deposit);
    }

    function test_S03_EmergencyRateCancellable() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);

        vm.warp(bond.getTerms().maturityDate + 31 days);
        vm.prank(admin);
        bond.signalMaturity();

        vm.prank(admin);
        bond.proposeEmergencyRedemptionRate(FACE_VALUE * 1e18 / 2);

        vm.prank(admin);
        bond.cancelEmergencyRedemptionRate();

        assertEq(bond.proposedEmergencyRedemptionRate(), 0);
    }

    // ---- S-04 : UPGRADE_DELAY = 7 days -------------------------------------

    function test_S04_UpgradeDelayIs7DaysOnBond() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        assertEq(bond.UPGRADE_DELAY(), 7 days);
    }

    function test_S04_UpgradeDelayIs7DaysOnFactory() public view {
        assertEq(factory.UPGRADE_DELAY(), 7 days);
    }

    // ---- S-05 : bindToken admin-only ---------------------------------------

    function test_S05_BindTokenRevertsForArbitraryCaller() public {
        address attacker = makeAddr("attacker");
        address fakeToken = makeAddr("fakeToken");
        vm.expectRevert(abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, compliance.COMPLIANCE_ADMIN_ROLE()
        ));
        vm.prank(attacker);
        compliance.bindToken(fakeToken);
    }

    function test_S05_FactoryCanBindNewBond() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        assertTrue(compliance.isTokenBound(address(bond)));
    }

    // ---- S-06 : IIdentity validation ---------------------------------------

    function test_S06_RegisterIdentityRejectsBadIdentity() public {
        BadIdentity bad = new BadIdentity();
        address user = makeAddr("user");
        vm.prank(admin);
        vm.expectRevert("Compliance: invalid identity contract");
        compliance.registerIdentity(user, IIdentity(address(bad)), 250);
    }

    function test_S06_RegisterIdentityAcceptsValidStub() public {
        address user = makeAddr("user");
        IdentityStub idStub = new IdentityStub(user);

        vm.prank(admin);
        compliance.registerIdentity(user, IIdentity(address(idStub)), 250);
        assertTrue(compliance.isVerified(user));
    }

    function test_S06_LegacyWhitelistStillWorks() public {
        address user = makeAddr("user");
        vm.prank(admin);
        compliance.whitelist(user);
        assertTrue(compliance.isVerified(user));
    }

    function test_ConfigurationRespectsProxyRolesAndInitialization() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        CorporateBond.BondTerms memory t = bond.getTerms();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        bond.initialize("Other", "OTH", t, 0, 0, address(compliance), address(feeCollector), alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize("Other", "OTH", t, 0, 0, address(compliance), address(feeCollector), alice);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bytes32(0)));
        vm.prank(alice);
        bond.setName("Other");
        vm.startPrank(admin);
        bond.setName("Bondary");
        bond.setSymbol("BND");
        bond.setOnchainID(bob);
        vm.stopPrank();
        assertEq(bond.name(), "Bondary");
        assertEq(bond.symbol(), "BND");
        assertEq(bond.onchainID(), bob);
        assertEq(bond.getTerms().issuer, issuer);
    }

    function test_ComplianceMigrationRequiresPreBindingAndRetiresOldBinding() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        ComplianceManager replacement = new ComplianceManager(admin);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, alice, keccak256("COMPLIANCE_ADMIN_ROLE")
        ));
        compliance.unbindToken(address(bond));
        vm.startPrank(admin);
        vm.expectRevert("Bond: not bound on new compliance");
        bond.setCompliance(address(replacement));
        assertTrue(compliance.isTokenBound(address(bond)));
        replacement.bindToken(address(bond));
        bond.setCompliance(address(replacement));
        bond.setIdentityRegistry(address(replacement));
        vm.stopPrank();
        assertFalse(compliance.isTokenBound(address(bond)));
        assertEq(address(bond.compliance()), address(replacement));
        assertEq(address(bond.identityRegistry()), address(replacement));
    }

    function test_TimelockedUpgradeRetainsBalancesAndConfiguration() public {
        CorporateBond bond = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(bond);
        CorporateBond next = new CorporateBond();
        vm.startPrank(admin);
        bond.proposeUpgrade(address(next));
        vm.expectRevert("Bond: upgrade timelocked");
        bond.upgradeToAndCall(address(next), "");
        vm.warp(bond.pendingUpgradeTimestamp());
        bond.upgradeToAndCall(address(next), "");
        assertEq(bond.balanceOf(alice), 50_000);
        assertEq(bond.pendingUpgradeImpl(), address(0));
        bond.setName("Bondary v2");
        assertEq(bond.name(), "Bondary v2");
        vm.stopPrank();
    }

    function test_FactoryPaginationHandlesMaximumLimit() public {
        _newBond(CorporateBond.PaymentMode.COUPON);
        CorporateBond second = _newBond(CorporateBond.PaymentMode.BULLET);
        (address[] memory page, uint256 total) = factory.allBondsPaged(1, type(uint256).max);
        assertEq(page.length, 1);
        assertEq(page[0], address(second));
        assertEq(total, 2);
    }

    function _defaulted() internal returns (CorporateBond b) {
        b = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(b);
        vm.warp(b.getTerms().maturityDate + 31 days);
        b.signalMaturity();
        vm.startPrank(admin);
        b.proposeEmergencyRedemptionRate(600_000 * 1e18);
        vm.warp(block.timestamp + 8 days);
        usdc.approve(address(b), 50_000 * FACE_VALUE);
        b.executeEmergencyRedemptionRate();
        vm.stopPrank();
    }

    function test_LegacyDefaultReconcilesBurnsBeforeFunding() public {
        CorporateBond b = _defaulted();
        // Clear only the post-upgrade supply slot to reproduce the old layout.
        vm.record();
        assertEq(b.defaultSupply(), 50_000);
        (bytes32[] memory slots,) = vm.accesses(address(b));
        vm.store(address(b), slots[slots.length - 1], 0);
        assertEq(b.defaultSupply(), 0);
        vm.prank(alice);
        b.redeemBonds(20_000);
        address[] memory holders = new address[](1);
        holders[0] = alice;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 20_000;
        bytes32 digest = keccak256(abi.encode(block.chainid, address(b), b.redemptionRate(), uint256(50_000), holders, amounts));
        CorporateBond next = new CorporateBond();
        DefaultMigration bridge = new DefaultMigration(address(b), address(next), digest);
        vm.startPrank(admin);
        b.proposeUpgrade(address(bridge));
        vm.warp(b.pendingUpgradeTimestamp());
        amounts[0]++;
        vm.expectRevert();
        b.upgradeToAndCall(address(bridge), abi.encodeCall(bridge.migrate, (50_000, holders, amounts)));
        amounts[0]--;
        b.upgradeToAndCall(address(bridge), abi.encodeCall(bridge.migrate, (50_000, holders, amounts)));
        assertEq(b.defaultSupply(), 50_000);
        b.fundRecovery(400_000);
        vm.stopPrank();
        vm.startPrank(alice);
        b.claimRecovery();
        b.redeemBonds(30_000);
        b.claimRecovery();
        vm.expectRevert();
        b.claimRecovery();
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 50_000 * FACE_VALUE);
    }

    function testFuzz_RecoveryPartialBurnAndLateInstalments(uint16 raw) public {
        CorporateBond b = _defaulted();
        uint256 n = bound(raw, 1, 49_999);
        vm.prank(alice);
        b.redeemBonds(n);
        vm.prank(admin);
        b.fundRecovery(100_000);
        vm.startPrank(alice);
        b.claimRecovery();
        assertEq(usdc.balanceOf(alice), n * 700_000);
        vm.expectRevert("Bond: nothing to recover");
        b.claimRecovery();
        b.redeemBonds(50_000 - n);
        vm.stopPrank();
        assertEq(uint8(b.state()), uint8(CorporateBond.State.CLOSED));
        vm.startPrank(admin);
        vm.expectRevert("Bond: exceeds principal");
        b.fundRecovery(300_001);
        b.fundRecovery(300_000);
        vm.stopPrank();
        vm.prank(alice);
        b.claimRecovery();
        assertEq(usdc.balanceOf(alice), 50_000 * FACE_VALUE);
        assertEq(usdc.balanceOf(address(b)), 0);
    }

    function test_RecoveryRestrictionsAndEntitlementTransfer() public {
        CorporateBond b = _defaulted();
        vm.prank(alice);
        b.transfer(bob, 100);
        vm.prank(bob);
        b.redeemBonds(100);
        vm.startPrank(admin);
        b.fundRecovery(200_000);
        b.setAddressFrozen(bob, true);
        vm.stopPrank();
        vm.startPrank(bob);
        vm.expectRevert("Bond: holder restricted");
        b.claimRecovery();
        vm.expectRevert();
        b.fundRecovery(1);
        vm.stopPrank();
        vm.prank(admin);
        b.setAddressFrozen(bob, false);
        vm.prank(bob);
        b.claimRecovery();
        assertEq(usdc.balanceOf(bob), 80_000_000);
        vm.prank(alice);
        vm.expectRevert("Bond: nothing to recover");
        b.claimRecovery();
    }

    function test_InvalidDefaultRates() public {
        CorporateBond b = _newBond(CorporateBond.PaymentMode.COUPON);
        _activate(b);
        vm.warp(b.getTerms().maturityDate + 31 days);
        b.signalMaturity();
        vm.startPrank(admin);
        vm.expectRevert("Bond: invalid recovery rate");
        b.proposeEmergencyRedemptionRate(1);
        vm.expectRevert("Bond: invalid recovery rate");
        b.proposeEmergencyRedemptionRate((FACE_VALUE + 1) * 1e18);
        vm.stopPrank();
    }

    function test_DefaultClaimSurvivesRecoveryAfterClosure() public {
        CorporateBond b = _defaulted();
        vm.prank(alice);
        b.redeemBonds(50_000);
        vm.prank(admin);
        b.fundRecovery(100_000);
        vm.prank(alice);
        b.claimRecovery();
        IdentityStub identity = new IdentityStub(bob);
        vm.startPrank(admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), address(b));
        b.recoveryAddress(alice, bob, address(identity));
        b.fundRecovery(300_000);
        vm.stopPrank();
        assertEq(b.redeemedInDefault(alice), 0);
        assertEq(b.recoveryPaid(bob), 50_000 * 100_000);
        vm.prank(bob);
        b.claimRecovery();
        assertEq(usdc.balanceOf(bob), 50_000 * 300_000);
        assertEq(usdc.balanceOf(address(b)), 0);
    }
}
