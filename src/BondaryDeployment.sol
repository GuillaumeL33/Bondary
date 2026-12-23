// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {BondFactory} from "./BondFactory.sol";
import {BondaryMarketplace} from "./BondaryMarketplace.sol";
import {ComplianceManager} from "./ComplianceManager.sol";
import {BondaryFeeCollector} from "./BondaryFeeCollector.sol";

/// @notice Wire a new stack in one transaction, even if the deployer is not
/// the admin Safe. The implementation is deployed separately to keep the
/// creation bytecode of each transaction below the EIP-3860 limit.
contract BondaryDeployment {
    ComplianceManager public immutable compliance;
    BondaryFeeCollector public immutable feeCollector;
    BondFactory public immutable factory;
    BondaryMarketplace public immutable marketplace;

    constructor(address admin, address implementation, bool whitelistTestAdmin) {
        require(admin != address(0) && admin != address(this), "Deployment: invalid admin");

        compliance = new ComplianceManager(address(this));
        feeCollector = new BondaryFeeCollector(address(this));
        factory = new BondFactory(admin, implementation, address(compliance), address(feeCollector));
        marketplace = new BondaryMarketplace(
            admin, address(compliance), address(feeCollector), address(factory), 50, 200
        );

        compliance.whitelist(address(marketplace));
        if (whitelistTestAdmin) compliance.whitelist(admin);
        compliance.grantRole(compliance.COMPLIANCE_ADMIN_ROLE(), address(factory));
        feeCollector.grantRole(feeCollector.DEFAULT_ADMIN_ROLE(), address(factory));
        feeCollector.grantRole(feeCollector.AUTHORIZED_SOURCE_ROLE(), address(marketplace));

        compliance.grantRole(compliance.DEFAULT_ADMIN_ROLE(), admin);
        compliance.grantRole(compliance.COMPLIANCE_ADMIN_ROLE(), admin);
        compliance.grantRole(compliance.KYC_OPERATOR_ROLE(), admin);
        feeCollector.grantRole(feeCollector.DEFAULT_ADMIN_ROLE(), admin);
        feeCollector.grantRole(feeCollector.WITHDRAWAL_ROLE(), admin);

        compliance.renounceRole(compliance.COMPLIANCE_ADMIN_ROLE(), address(this));
        compliance.renounceRole(compliance.KYC_OPERATOR_ROLE(), address(this));
        compliance.renounceRole(compliance.DEFAULT_ADMIN_ROLE(), address(this));
        feeCollector.renounceRole(feeCollector.WITHDRAWAL_ROLE(), address(this));
        feeCollector.renounceRole(feeCollector.DEFAULT_ADMIN_ROLE(), address(this));
    }
}
