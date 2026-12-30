// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BondStorage, CorporateBond} from "./CorporateBond.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// One-shot UUPS bridge. The existing upgrade delay commits to the target,
/// affected proxy and independently reconciled redemption ledger together.
/// Call migrate in the SAME upgradeToAndCall transaction, never as a later step.
contract DefaultMigration is BondStorage, UUPSUpgradeable {
    address public immutable issue;
    address public immutable target;
    bytes32 public immutable ledger;
    event DefaultRestored(bytes32 indexed ledgerHash, uint256 supply, uint256 historical);
    event RedemptionRestored(address indexed holder, uint256 units);

    constructor(address proxy, address next, bytes32 digest) {
        require(proxy.code.length != 0 && next != proxy && digest != bytes32(0));
        require(UUPSUpgradeable(next).proxiableUUID() == ERC1967Utils.IMPLEMENTATION_SLOT);
        issue = proxy;
        target = next;
        ledger = digest;
    }

    function migrate(uint256 supply, address[] calldata holders, uint256[] calldata units)
        external
        onlyProxy
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(address(this) == issue && holders.length == units.length);
        require(ledger == keccak256(abi.encode(block.chainid, issue, redemptionRate, supply, holders, units)));
        require(state == CorporateBond.State.MATURED || state == CorporateBond.State.CLOSED);
        require(defaultSupply == 0 && recoveredPerBond == 0 && supply > 0);
        require(redemptionRate > 0 && redemptionRate < terms.faceValue * PRECISION);
        require(redemptionRate % PRECISION == 0);
        require(
            IERC20(terms.paymentToken).balanceOf(address(this)) >= couponEligibleSupply * (redemptionRate / PRECISION)
        );
        require(totalSupply() <= couponEligibleSupply && couponEligibleSupply <= supply);
        if (state == CorporateBond.State.CLOSED) require(couponEligibleSupply == 0);
        uint256 historical;
        address previous;
        for (uint256 i; i < holders.length; ++i) {
            address holder = holders[i];
            require(holder > previous && units[i] != 0);
            require(redeemedInDefault[holder] == 0 && recoveryPaid[holder] == 0);
            redeemedInDefault[holder] = units[i];
            historical += units[i];
            previous = holder;
            emit RedemptionRestored(holder, units[i]);
        }
        require(historical + couponEligibleSupply == supply);
        defaultSupply = supply;
        emit DefaultRestored(ledger, supply, historical);
        ERC1967Utils.upgradeToAndCall(target, "");
    }

    // If installed without calldata, only the previously committed target is reachable.
    function _authorizeUpgrade(address next) internal view override onlyRole(DEFAULT_ADMIN_ROLE) {
        require(next == target);
    }
}
