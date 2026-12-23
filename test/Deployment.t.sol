// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {BondaryDeployment} from "../src/BondaryDeployment.sol";
import {CorporateBond, BondConfiguration} from "../src/CorporateBond.sol";
import {ComplianceManager} from "../src/ComplianceManager.sol";
import {BondaryFeeCollector} from "../src/BondaryFeeCollector.sol";

contract DeploymentTest is Test {
    address admin = makeAddr("multisig");
    address deployer = makeAddr("deployer");

    function test_ProductionRolesAndCodeSize() public {
        address implementation = deployCode("CorporateBond.sol:CorporateBond");
        assertLe(implementation.code.length, 24_576);
        assertLe(type(BondConfiguration).runtimeCode.length, 24_576);
        assertLe(vm.getCode("CorporateBond.sol:CorporateBond").length, 49_152);
        assertLe(type(BondaryDeployment).creationCode.length + 96, 49_152);

        vm.prank(deployer);
        BondaryDeployment stack = new BondaryDeployment(admin, implementation, false);
        ComplianceManager cm = stack.compliance();
        BondaryFeeCollector fc = stack.feeCollector();
        assertTrue(cm.hasRole(cm.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(cm.hasRole(cm.KYC_OPERATOR_ROLE(), admin));
        assertTrue(cm.hasRole(cm.COMPLIANCE_ADMIN_ROLE(), admin));
        assertTrue(fc.hasRole(fc.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(fc.hasRole(fc.WITHDRAWAL_ROLE(), admin));
        assertTrue(cm.hasRole(cm.COMPLIANCE_ADMIN_ROLE(), address(stack.factory())));
        assertTrue(fc.hasRole(fc.DEFAULT_ADMIN_ROLE(), address(stack.factory())));
        assertTrue(fc.hasRole(fc.AUTHORIZED_SOURCE_ROLE(), address(stack.marketplace())));
        assertTrue(cm.isVerified(address(stack.marketplace())));
        assertFalse(cm.isVerified(admin));
        assertTrue(stack.factory().hasRole(stack.factory().BOND_CREATOR_ROLE(), admin));
        assertTrue(stack.marketplace().hasRole(stack.marketplace().ADMIN_ROLE(), admin));
        _assertNoBootstrapRoles(cm, fc, deployer);
        _assertNoBootstrapRoles(cm, fc, address(stack));
    }

    function _assertNoBootstrapRoles(ComplianceManager cm, BondaryFeeCollector fc, address subject) private view {
        assertFalse(cm.hasRole(cm.DEFAULT_ADMIN_ROLE(), subject));
        assertFalse(cm.hasRole(cm.KYC_OPERATOR_ROLE(), subject));
        assertFalse(cm.hasRole(cm.COMPLIANCE_ADMIN_ROLE(), subject));
        assertFalse(fc.hasRole(fc.DEFAULT_ADMIN_ROLE(), subject));
        assertFalse(fc.hasRole(fc.WITHDRAWAL_ROLE(), subject));
    }

    function test_SepoliaWhitelistsAdmin() public {
        address implementation = deployCode("CorporateBond.sol:CorporateBond");
        BondaryDeployment stack = new BondaryDeployment(admin, implementation, true);
        assertTrue(stack.compliance().isVerified(admin));
    }
}
